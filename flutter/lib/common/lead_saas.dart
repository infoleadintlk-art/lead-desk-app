// Lead Desk <-> Lead SaaS (owner 2026-12-16/17). The app never sees a Lead SaaS password or code:
// "Sign in with Lead SaaS" opens the browser where the person is already signed in, they press Link, and
// this app collects its own device key (only its SHA-256 is kept on the server). Every call then goes to
// one server function, leaddesk_dev, which applies the same rules as Lead SaaS:
//   admins: PC passwords filled in when connecting (12 hours after a link with the authenticator);
//   everyone: requests to this computer, a 6-character password that works for at most 1 hour,
//   the connection log, and an idle check (20 minutes without mouse or keys -> 3 minutes to answer).
// Client PCs use an invite code instead (no account): a long-term password, removable by the client.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../common.dart';
import '../models/platform_model.dart';

const String kLeadApi = 'https://btlxguebauphmuvokgoj.supabase.co/rest/v1/rpc/';
// Public "anon" key of Lead SaaS (the same one every browser gets); it opens nothing by itself.
const String kLeadAnon = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImJ0bHhndWViYXVwaG11dm9rZ29qIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzUzMTcwNzMsImV4cCI6MjA5MDg5MzA3M30.tpJ0XkjVafj8zvdE_2WPUfq0GO_xfYa-0T1yLC6KruM';
const String kLeadSite = 'https://app.leadintlk.com';
const String _kKey = 'lead-device-key';
const String _kName = 'lead-device-name';
const String _kInviteToken = 'lead-invite-remove';

Future<Map<String, dynamic>> _rpc(String fn, Map<String, dynamic> args, {int seconds = 15}) async {
  try {
    final r = await http
        .post(Uri.parse('$kLeadApi$fn'),
            headers: {
              'apikey': kLeadAnon,
              'Authorization': 'Bearer $kLeadAnon',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(args))
        .timeout(Duration(seconds: seconds));
    if (r.statusCode != 200) return {'ok': false, 'code': 'http_${r.statusCode}'};
    final d = jsonDecode(utf8.decode(r.bodyBytes));
    if (d is Map<String, dynamic>) return d;
    return {'ok': true, 'value': d};
  } catch (_) {
    return {'ok': false, 'code': 'offline'};
  }
}

String _random(int bytes) {
  final r = Random.secure();
  return base64Url.encode(List<int>.generate(bytes, (_) => r.nextInt(256))).replaceAll('=', '');
}

class LeadSaas {
  LeadSaas._();
  static final LeadSaas I = LeadSaas._();

  final ValueNotifier<String?> name = ValueNotifier(null); // signed-in person, null = not linked
  final ValueNotifier<bool> admin = ValueNotifier(false);
  final ValueNotifier<bool> linking = ValueNotifier(false);
  final ValueNotifier<List<Map<String, dynamic>>> requests = ValueNotifier(const []);
  final ValueNotifier<Map<String, dynamic>?> tempPw = ValueNotifier(null); // {password, expires_at}
  final ValueNotifier<bool> invited = ValueNotifier(false);
  Timer? _poll;
  String _myId = '';

  Future<String> myId() async {
    if (_myId.isEmpty) _myId = (await bind.mainGetMyId()).replaceAll(' ', '');
    return _myId;
  }

  String get _key => bind.mainGetLocalOption(key: _kKey);

  Future<Map<String, dynamic>> dev(String action, [Map<String, dynamic> args = const {}, int seconds = 15]) async {
    if (_key.length != 64) return {'ok': false, 'code': 'not_linked'};
    final r = await _rpc('leaddesk_dev', {'_ld_id': await myId(), '_token': _key, '_action': action, '_args': args}, seconds: seconds);
    if (r['code'] == 'not_linked') _forget();
    return r;
  }

  void _forget() {
    bind.mainSetLocalOption(key: _kKey, value: '');
    bind.mainSetLocalOption(key: _kName, value: '');
    name.value = null;
    admin.value = false;
    requests.value = const [];
  }

  /// Main window only: say hello, then look for requests and passwords every 20 seconds.
  Future<void> start() async {
    invited.value = bind.mainGetLocalOption(key: _kInviteToken).isNotEmpty;
    final saved = bind.mainGetLocalOption(key: _kName);
    if (_key.length == 64) {
      name.value = saved.isEmpty ? 'Lead SaaS' : saved;
      await hello();
    }
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 20), (_) => tick());
    unawaited(tick());
  }

  Future<void> hello() async {
    final r = await dev('hello', {'version': 'leaddesk-1.5.4'});
    if (r['ok'] == true) {
      name.value = (r['name'] as String?) ?? name.value;
      bind.mainSetLocalOption(key: _kName, value: name.value ?? '');
      admin.value = r['admin'] == true;
    }
  }

  Future<void> tick() async {
    if (name.value == null) return;
    final r = await dev('requests');
    if (r['ok'] == true) {
      requests.value = List<Map<String, dynamic>>.from((r['requests'] as List? ?? []).whereType<Map>().map((e) => Map<String, dynamic>.from(e)));
    }
    await _applyTemp();
  }

  // A 1-hour password made here or in Lead SaaS: put on this computer until it ends.
  Future<void> _applyTemp() async {
    final r = await dev('temp_take');
    if (r['ok'] != true) return;
    final pw = r['password'] as String?;
    final exp = DateTime.tryParse((r['expires_at'] as String?) ?? '');
    if (pw != null && bind.mainGetOptionSync(key: 'lead-temp-burned') == pw) {
      // 10 wrong tries ended it on this computer: end it in Lead SaaS too instead of putting it back
      await dev('temp_end');
      tempPw.value = null;
      return;
    }
    if (pw == null || exp == null || !RegExp(r'^[A-Z2-9]{3}-[A-Z2-9]{3}$').hasMatch(pw)) {
      if (bind.mainGetOptionSync(key: 'lead-temp-pw').isNotEmpty) {
        await bind.mainSetOption(key: 'lead-temp-pw', value: '');
      }
      tempPw.value = null;
      return;
    }
    if (bind.mainGetOptionSync(key: 'lead-temp-pw') != pw) {
      await bind.mainSetOption(key: 'lead-temp-until', value: (exp.millisecondsSinceEpoch ~/ 1000).toString());
      await bind.mainSetOption(key: 'lead-temp-pw', value: pw);
    }
    tempPw.value = {'password': pw, 'expires_at': exp};
  }

  Future<String?> makeTempPassword([String? requestId]) async {
    final r = await dev('temp_make', {if (requestId != null) 'request': requestId});
    if (r['ok'] != true || r['password'] == null) return r['message'] as String? ?? 'Could not make a password';
    await _applyTemp();
    await tick();
    return null;
  }

  Future<void> endTempPassword() async {
    await dev('temp_end');
    await bind.mainSetOption(key: 'lead-temp-pw', value: '');
    tempPw.value = null;
  }

  Future<void> decide(String requestId, bool approve) async {
    await dev('decide', {'request': requestId, 'approve': approve});
    await tick();
  }

  String? _nonce;

  /// Step 1: opens Lead SaaS in the browser; the person presses Link there and gets a code.
  Future<String?> link() async {
    final id = await myId();
    _nonce = _random(32);
    final host = Platform.localHostname;
    final p = Platform.isMacOS ? 'macos' : Platform.isWindows ? 'windows' : 'linux';
    final url = Uri.parse('$kLeadSite/dashboard/leaddesk-link').replace(queryParameters: {'id': id, 'n': _nonce!, 'h': host, 'p': p});
    if (!await launchUrl(url, mode: LaunchMode.externalApplication)) return 'Could not open the browser';
    linking.value = true;
    return 'Press Link in Lead SaaS, then type the code it shows here.';
  }

  /// Step 2: the code from the Lead SaaS page (someone who sent you a link never sees it).
  Future<String?> finishLink(String code) async {
    if (_nonce == null) return 'Press Sign in with Lead SaaS first.';
    final r = await _rpc('leaddesk_link_take', {'_ld_id': await myId(), '_nonce': _nonce, '_code': code});
    if (r['ok'] == true && r['token'] is String) {
      bind.mainSetLocalOption(key: _kKey, value: r['token'] as String);
      name.value = (r['name'] as String?) ?? 'Lead SaaS';
      bind.mainSetLocalOption(key: _kName, value: name.value!);
      admin.value = r['admin'] == true;
      _nonce = null;
      linking.value = false;
      unawaited(tick());
      return null;
    }
    return const {
          'wrong_code': 'That code is wrong. Check it (3 wrong codes end the link).',
          'not_linked_yet': 'Press Link in Lead SaaS first, or start again: the link lasts 10 minutes.',
          'taken': 'This Lead Desk ID belongs to someone else. Ask IT.',
          'bad_code': 'The code has 8 letters and numbers, like K7MQ-4XRA.',
        }[r['code']] ??
        'Could not sign in right now.';
  }

  void cancelLink() { _nonce = null; linking.value = false; }

  Future<void> signOut() async {
    await dev('unlink');
    _forget();
  }

  /// Admins: this PC's password, filled in when connecting. null = ask the usual way.
  Future<String?> passwordFor(String id) async {
    if (!admin.value) return null;
    // short wait: a slow or offline Lead SaaS must not hold up connecting (then the password is asked as usual)
    final r = await dev('password_for_id', {'target': id.replaceAll(' ', '')}, 3);
    if (r['ok'] == true && r['password'] is String) return r['password'] as String;
    if (r['code'] == 'admin_expired') admin.value = false;
    return null;
  }

  /// Ask the owner of [target] for access or a password (works without a link too, with a typed name).
  Future<String> ask(String target, String kind, {String typedName = ''}) async {
    final t = target.replaceAll(' ', '');
    final r = name.value != null
        ? await dev('request', {'target': t, 'kind': kind})
        : await _rpc('leaddesk_request', {'_target_ld_id': t, '_kind': kind, '_name': typedName, '_requester_ld_id': await myId()});
    if (r['ok'] == true) return 'Asked. The owner gets a notice in Lead SaaS and in Lead Desk.';
    if (r['code'] == 'too_many') return 'Too many requests. Try again later.';
    if (r['code'] == 'not_registered') return 'That computer does not take requests (not signed in to Lead Desk).';
    return 'Could not ask right now.';
  }

  Future<int?> sessionStart(String target, String method) async {
    final r = await dev('session_start', {'target': target.replaceAll(' ', ''), 'method': method});
    return r['ok'] == true ? (r['session'] as num?)?.toInt() : null;
  }

  Future<void> sessionEnd(int? session, String reason) async {
    if (session == null) return;
    await dev('session_end', {'session': session, 'reason': reason});
  }

  // ---------- client PCs (invite code from Lead International) ----------
  Future<String?> redeemInvite(String code) async {
    final r = await _rpc('leaddesk_invite_redeem', {'_code': code.trim().toUpperCase(), '_ld_id': await myId(), '_hostname': Platform.localHostname});
    if (r['ok'] != true) {
      return const {
            'wrong_code': 'That code is wrong or has ended.',
            'too_many': 'Too many tries. Try again in an hour.',
            'id_in_use': 'This computer is already part of Lead International.',
            'already_added': 'This computer is already added.',
          }[r['code']] ??
          'Could not use the code right now.';
    }
    final ok = await bind.mainSetPermanentPasswordWithResult(password: r['password'] as String);
    if (!ok) return 'Lead Desk could not save the password. Try again.';
    bind.mainSetLocalOption(key: _kInviteToken, value: r['remove_token'] as String);
    invited.value = true;
    return null;
  }

  Future<void> removeInvite() async {
    final tok = bind.mainGetLocalOption(key: _kInviteToken);
    if (tok.isEmpty) return;
    final r = await _rpc('leaddesk_outside_remove', {'_ld_id': await myId(), '_token': tok});
    // only a removal Lead SaaS confirmed clears the password (an office PC's password is never touched)
    if (r['ok'] != true) return;
    await bind.mainSetPermanentPasswordWithResult(password: '');
    bind.mainSetLocalOption(key: _kInviteToken, value: '');
    invited.value = false;
  }
}

// ---------- the panel under the ID / password on the home page ----------
class LeadSaasPanel extends StatefulWidget {
  const LeadSaasPanel({Key? key}) : super(key: key);
  @override
  State<LeadSaasPanel> createState() => _LeadSaasPanelState();
}

class _LeadSaasPanelState extends State<LeadSaasPanel> {
  final _invite = TextEditingController();
  final _code = TextEditingController();
  String? _msg;
  bool _busy = false;
  final s = LeadSaas.I;

  @override
  void initState() {
    super.initState();
    s.start();
  }

  Future<void> _run(Future<String?> Function() f) async {
    setState(() { _busy = true; _msg = null; });
    final m = await f();
    if (mounted) setState(() { _busy = false; _msg = m; });
  }

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: ValueListenableBuilder<String?>(
        valueListenable: s.name,
        builder: (_, who, __) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (who == null) ...[
            ValueListenableBuilder<bool>(
              valueListenable: s.linking,
              builder: (_, linking, __) => linking
                  ? Row(children: [
                      Expanded(child: TextField(controller: _code, style: small, decoration: const InputDecoration(isDense: true, hintText: 'Code from Lead SaaS'))),
                      IconButton(tooltip: 'Sign in', icon: const Icon(Icons.arrow_forward, size: 18),
                          onPressed: _busy ? null : () => _run(() => s.finishLink(_code.text))),
                      IconButton(tooltip: 'Cancel', icon: const Icon(Icons.close, size: 16), onPressed: () { s.cancelLink(); setState(() => _msg = null); }),
                    ])
                  : ElevatedButton(onPressed: _busy ? null : () => _run(s.link), child: const Text('Sign in with Lead SaaS')),
            ),
            const SizedBox(height: 8),
            ValueListenableBuilder<bool>(
              valueListenable: s.invited,
              builder: (_, invited, __) => invited
                  ? OutlinedButton(onPressed: _busy ? null : () => _run(() async { await s.removeInvite(); return 'Lead International can no longer open this computer.'; }),
                      child: const Text('Remove Lead International access'))
                  : Row(children: [
                      Expanded(child: TextField(controller: _invite, style: small, decoration: const InputDecoration(isDense: true, hintText: 'Invite code'))),
                      IconButton(tooltip: 'Use code', icon: const Icon(Icons.arrow_forward, size: 18),
                          onPressed: _busy ? null : () => _run(() => s.redeemInvite(_invite.text))),
                    ]),
            ),
          ] else ...[
            Row(children: [
              const Icon(Icons.verified_user_outlined, size: 16),
              const SizedBox(width: 6),
              Expanded(child: Text(who, style: small, overflow: TextOverflow.ellipsis)),
              InkWell(onTap: () => _run(() async { await s.signOut(); return null; }), child: Text('Sign out', style: small?.copyWith(color: MyTheme.accent))),
            ]),
            ValueListenableBuilder<Map<String, dynamic>?>(
              valueListenable: s.tempPw,
              builder: (_, t, __) => t == null
                  ? const SizedBox.shrink()
                  : Container(
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(border: Border.all(color: MyTheme.accent), borderRadius: BorderRadius.circular(8)),
                      child: Column(children: [
                        Text('1-hour password', style: small),
                        SelectableText(t['password'] as String, style: const TextStyle(fontSize: 22, letterSpacing: 3, fontWeight: FontWeight.w600)),
                        Text('until ${TimeOfDay.fromDateTime((t['expires_at'] as DateTime).toLocal()).format(context)}', style: small),
                        TextButton(onPressed: () => s.endTempPassword(), child: const Text('End now')),
                      ]),
                    ),
            ),
            ValueListenableBuilder<List<Map<String, dynamic>>>(
              valueListenable: s.requests,
              builder: (_, reqs, __) => Column(children: [
                for (final r in reqs)
                  Container(
                    margin: const EdgeInsets.only(top: 8),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: MyTheme.accent.withOpacity(0.08), borderRadius: BorderRadius.circular(8)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${r['requester_name']} ${r['kind'] == 'password' ? 'asks for a password' : 'wants to connect'}', style: small),
                      Row(children: [
                        TextButton(onPressed: () => _run(() => s.makeTempPassword(r['id'] as String)), child: const Text('Give password')),
                        TextButton(onPressed: () => s.decide(r['id'] as String, false), child: const Text('No')),
                      ]),
                    ]),
                  ),
              ]),
            ),
          ],
          if (_msg != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_msg!, style: small)),
        ]),
      ),
    );
  }
}

// ---------- idle check on a remote session (owner: 20 minutes quiet -> 3 minutes to answer) ----------
class LeadIdleGuard extends StatefulWidget {
  final Widget child;
  final String peerId;
  final VoidCallback onIdleClose;
  const LeadIdleGuard({Key? key, required this.child, required this.peerId, required this.onIdleClose}) : super(key: key);
  @override
  State<LeadIdleGuard> createState() => _LeadIdleGuardState();
}

class _LeadIdleGuardState extends State<LeadIdleGuard> {
  static const _quiet = Duration(minutes: 20);
  static const _answer = Duration(minutes: 3);
  DateTime _last = DateTime.now();
  Timer? _t;
  bool _asking = false;

  bool _onKey(KeyEvent e) { _last = DateTime.now(); return false; }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    _t = Timer.periodic(const Duration(seconds: 30), (_) => _check());
  }

  @override
  void dispose() {
    _t?.cancel();
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  Future<void> _check() async {
    if (_asking || DateTime.now().difference(_last) < _quiet || !mounted) return;
    _asking = true;
    final stay = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _IdleDialog(answer: _answer),
    );
    _asking = false;
    _last = DateTime.now();
    if (stay != true) widget.onIdleClose();
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _last = DateTime.now(),
        onPointerMove: (_) => _last = DateTime.now(),
        onPointerHover: (_) => _last = DateTime.now(),
        onPointerSignal: (_) => _last = DateTime.now(),
        child: widget.child,
      );
}

class _IdleDialog extends StatefulWidget {
  final Duration answer;
  const _IdleDialog({required this.answer});
  @override
  State<_IdleDialog> createState() => _IdleDialogState();
}

class _IdleDialogState extends State<_IdleDialog> {
  late int _left = widget.answer.inSeconds;
  Timer? _t;
  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _left--);
      if (_left <= 0) { _t?.cancel(); Navigator.of(context).pop(false); }
    });
  }
  @override
  void dispose() { _t?.cancel(); super.dispose(); }
  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Still working?'),
        content: Text('Nothing has moved for 20 minutes. This connection closes in '
            '${_left ~/ 60}:${(_left % 60).toString().padLeft(2, '0')}.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Close now')),
          ElevatedButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Continue')),
        ],
      );
}

// ---------- connection log hooks (remote windows run in their own engine: the method travels as a local option) ----------
final Map<String, int?> _leadSessions = {};
final Set<String> _leadIdle = {};

void leadNoteMethod(String id, String method) =>
    bind.mainSetLocalOption(key: 'lead-method-${id.replaceAll(' ', '')}', value: method);

Future<void> leadSessionOpened(String id) async {
  final k = id.replaceAll(' ', '');
  if (_leadSessions.containsKey(k)) return;
  _leadSessions[k] = null;
  final m = bind.mainGetLocalOption(key: 'lead-method-$k');
  int? s;
  if (m == 'password' || m == 'temp_password') s = await LeadSaas.I.sessionStart(k, m);
  // a method the server cannot confirm is still logged, as an accepted connection
  s ??= await LeadSaas.I.sessionStart(k, 'accept');
  _leadSessions[k] = s;
}

void leadIdleClosing(String id) => _leadIdle.add(id.replaceAll(' ', ''));

Future<void> leadSessionClosed(String id) async {
  final k = id.replaceAll(' ', '');
  final s = _leadSessions.remove(k);
  await LeadSaas.I.sessionEnd(s, _leadIdle.remove(k) ? 'idle' : 'closed');
}
