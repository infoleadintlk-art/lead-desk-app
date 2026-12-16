// Lead Desk additions: peer screen thumbnails and the admin-managed home background.
// Kept in one file so the upstream code only needs thin hooks.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../common.dart';
import '../consts.dart';
import '../models/model.dart';
import '../models/platform_model.dart';

// Only images from our own Lead SaaS storage are ever downloaded.
const String kLeadBgHost = 'btlxguebauphmuvokgoj.supabase.co';
const String kLeadBgManifest =
    'https://$kLeadBgHost/storage/v1/object/public/leaddesk/backgrounds.json';
const int _kLeadBgMaxBytes = 4 * 1024 * 1024;

String? _leadDir;

Future<String?> _ensureLeadDir() async {
  if (_leadDir != null) return _leadDir;
  try {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}leaddesk');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    _leadDir = dir.path;
  } catch (e) {
    debugPrint('Lead Desk: no app support dir: $e');
  }
  return _leadDir;
}

/// Call once per Flutter engine (main window and each remote window).
Future<void> leadDeskInit() async {
  await _ensureLeadDir();
}

String _safeId(String id) => id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

/// The last screen picture of a peer, or null (then the card shows the OS logo).
File? leadThumbFile(String peerId) {
  final dir = _leadDir;
  if (dir == null || peerId.isEmpty) return null;
  final f = File('$dir${Platform.pathSeparator}thumb_${_safeId(peerId)}.png');
  return f.existsSync() ? f : null;
}

/// Forget a peer's picture (e.g. after the PC was reset), so the logo shows again.
void leadForgetThumb(String peerId) {
  final f = leadThumbFile(peerId);
  try {
    f?.deleteSync();
  } catch (_) {}
}

final Set<String> _autoShotSessions = {};

/// A few seconds after the first frame, ask the remote side for one screenshot.
/// The answer is stored as the card picture without showing any dialog.
void leadScheduleThumb(FFI ffi) {
  Timer(const Duration(seconds: 4), () {
    try {
      if (ffi.closed) return;
      final sid = ffi.sessionId;
      final supported = bind.sessionGetCommonSync(
          sessionId: sid, key: 'is_screenshot_supported', param: '');
      if (supported != 'true') return;
      final display = ffi.ffiModel.pi.currentDisplay;
      if (display == kAllDisplayValue) return;
      if (ffi.ffiModel.timerScreenshot != null) return;
      _autoShotSessions.add(sid.toString());
      bind.sessionTakeScreenshot(sessionId: sid, display: display);
    } catch (e) {
      debugPrint('Lead Desk: thumbnail request failed: $e');
    }
  });
}

/// Returns true when this screenshot answer was our automatic one (handled here).
bool leadTakeAutoShot(SessionID sessionId, String peerId, String msg) {
  if (!_autoShotSessions.remove(sessionId.toString())) return false;
  if (msg.isNotEmpty) {
    bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
    return true;
  }
  () async {
    final dir = await _ensureLeadDir();
    if (dir == null) {
      bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
      return;
    }
    final path =
        '$dir${Platform.pathSeparator}thumb_${_safeId(peerId)}.png';
    final res =
        await bind.sessionHandleScreenshot(sessionId: sessionId, action: '0:$path');
    if (res.isNotEmpty) {
      debugPrint('Lead Desk: thumbnail not saved: $res');
    }
  }();
  return true;
}

/// The picture for a peer card: the saved screen picture, else [fallback].
Widget leadThumbOr(String peerId, Widget fallback) {
  final f = leadThumbFile(peerId);
  if (f == null) return fallback;
  int stamp = 0;
  try {
    stamp = f.lastModifiedSync().millisecondsSinceEpoch;
  } catch (_) {}
  return Image.file(
    f,
    key: ValueKey('$peerId-$stamp'),
    fit: BoxFit.cover,
    width: double.infinity,
    height: double.infinity,
    cacheWidth: 480,
    gaplessPlayback: true,
    errorBuilder: (_, __, ___) => fallback,
  );
}

// ---------------------------------------------------------------- background

final ValueNotifier<File?> leadBackground = ValueNotifier<File?>(null);

bool _isOurUrl(String url) {
  final u = Uri.tryParse(url);
  return u != null && u.scheme == 'https' && u.host == kLeadBgHost && !u.hasPort;
}

/// Downloads the admin-chosen background (set in Lead SaaS) and keeps the last
/// good copy on disk, so the app still shows it when offline.
Future<void> leadRefreshBackground() async {
  final dir = await _ensureLeadDir();
  if (dir == null) return;
  final cached = File('$dir${Platform.pathSeparator}background.img');
  if (cached.existsSync()) leadBackground.value = cached;
  try {
    final r = await http
        .get(Uri.parse(kLeadBgManifest))
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200 || r.bodyBytes.length > 64 * 1024) return;
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    final images = (j is Map ? j['images'] : null);
    if (images is! List || images.isEmpty) return;
    final urls = images.whereType<String>().where(_isOurUrl).toList();
    if (urls.isEmpty) return;
    final pick = urls[DateTime.now().day % urls.length];
    final img = await http.get(Uri.parse(pick)).timeout(const Duration(seconds: 20));
    final ct = img.headers['content-type'] ?? '';
    if (img.statusCode != 200 ||
        !(ct.startsWith('image/jpeg') ||
            ct.startsWith('image/png') ||
            ct.startsWith('image/webp')) ||
        img.bodyBytes.isEmpty ||
        img.bodyBytes.length > _kLeadBgMaxBytes) {
      return;
    }
    final tmp = File('${cached.path}.part');
    await tmp.writeAsBytes(img.bodyBytes, flush: true);
    await tmp.rename(cached.path);
    leadBackground.value = null;
    leadBackground.value = cached;
  } catch (e) {
    debugPrint('Lead Desk: background not updated: $e');
  }
}

/// Paints the background picture (or the soft pink-coral wash) behind [child].
Widget leadBackgroundLayer({required Widget child}) {
  return ValueListenableBuilder<File?>(
    valueListenable: leadBackground,
    builder: (context, file, _) {
      final dark = Theme.of(context).brightness == Brightness.dark;
      final wash = dark
          ? const [Color(0xE6181C25), Color(0xE6181C25)]
          : const [Color(0xEBFFFFFF), Color(0xD9FFFFFF)];
      return Stack(
        fit: StackFit.expand,
        children: [
          if (file != null)
            Image.file(file,
                key: ValueKey(file.lastModifiedSync().millisecondsSinceEpoch),
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => const SizedBox.shrink())
          else
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x26CF4DB8), Color(0x26E37F78)],
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: wash,
              ),
            ),
          ),
          child,
        ],
      );
    },
  );
}
