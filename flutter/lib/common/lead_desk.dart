// Lead Desk additions: peer screen thumbnails and the admin-managed home background.
// Kept in one file so the upstream code only needs thin hooks.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
final Map<String, int> _thumbStamps = {};

/// A few seconds after the first frame, ask the remote side for one screenshot.
/// The answer is stored (small, 480 px wide) as the card picture without any dialog.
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
      final key = sid.toString();
      _autoShotSessions.add(key);
      // Blocks the manual "Take screenshot" while ours is pending, and gives up after 10 s,
      // so a lost answer can never swallow the user's own screenshot later.
      ffi.ffiModel.timerScreenshot = Timer(const Duration(seconds: 10), () {
        ffi.ffiModel.timerScreenshot = null;
        _autoShotSessions.remove(key);
      });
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
    final finalPath = '$dir${Platform.pathSeparator}thumb_${_safeId(peerId)}.png';
    final partPath = '$finalPath.part';
    final part = File(partPath);
    try {
      final res = await bind.sessionHandleScreenshot(
          sessionId: sessionId, action: '0:$partPath');
      if (res.isNotEmpty || !part.existsSync()) return;
      // keep only a small copy: decode at 480 px wide and re-encode
      final codec = await ui.instantiateImageCodec(await part.readAsBytes(),
          targetWidth: 480);
      final frame = await codec.getNextFrame();
      final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      if (png == null) return;
      final small = File('$finalPath.small');
      await small.writeAsBytes(png.buffer.asUint8List(), flush: true);
      await small.rename(finalPath);
    } catch (e) {
      debugPrint('Lead Desk: thumbnail not saved: $e');
    } finally {
      try {
        if (part.existsSync()) part.deleteSync();
      } catch (_) {}
    }
  }();
  return true;
}

/// The picture for a peer card: the saved screen picture, else [fallback].
Widget leadThumbOr(String peerId, File? file, Widget fallback) {
  if (file == null) return fallback;
  int stamp = 0;
  try {
    stamp = file.lastModifiedSync().millisecondsSinceEpoch;
  } catch (_) {
    return fallback;
  }
  final last = _thumbStamps[peerId];
  if (last != null && last != stamp) {
    ResizeImage(FileImage(file), width: 480).evict();
  }
  _thumbStamps[peerId] = stamp;
  return Image.file(
    file,
    key: ValueKey('$peerId-$stamp'),
    fit: BoxFit.cover,
    alignment: Alignment.topCenter,
    width: double.infinity,
    height: double.infinity,
    cacheWidth: 480,
    gaplessPlayback: true,
    errorBuilder: (_, __, ___) => fallback,
  );
}

// ---------------------------------------------------------------- background

final ValueNotifier<File?> leadBackground = ValueNotifier<File?>(null);
int _bgStamp = 0;

bool _isOurUrl(String url) {
  final u = Uri.tryParse(url);
  return u != null && u.scheme == 'https' && u.host == kLeadBgHost && !u.hasPort;
}

/// GET without following redirects, stopping as soon as [maxBytes] is passed.
Future<Uint8List?> _fetchLimited(http.Client c, String url, int maxBytes) async {
  if (!_isOurUrl(url)) return null;
  final req = http.Request('GET', Uri.parse(url))..followRedirects = false;
  final resp = await c.send(req).timeout(const Duration(seconds: 20));
  if (resp.statusCode != 200) return null;
  if ((resp.contentLength ?? 0) > maxBytes) return null;
  final out = BytesBuilder(copy: false);
  await for (final chunk in resp.stream.timeout(const Duration(seconds: 30))) {
    out.add(chunk);
    if (out.length > maxBytes) return null;
  }
  return out.takeBytes();
}

bool _looksLikeImage(Uint8List b) {
  if (b.length < 12) return false;
  final png = b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47;
  final jpg = b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;
  final webp = b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
      b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50;
  return png || jpg || webp;
}

Future<void> _showBackground(File f) async {
  try {
    _bgStamp = f.lastModifiedSync().millisecondsSinceEpoch;
  } catch (_) {
    return;
  }
  await FileImage(f).evict();
  leadBackground.value = null;
  leadBackground.value = f;
}

/// Downloads the admin-chosen background (set in Lead SaaS) and keeps the last
/// good copy on disk, so the app still shows it when offline.
Future<void> leadRefreshBackground() async {
  final dir = await _ensureLeadDir();
  if (dir == null) return;
  final cached = File('$dir${Platform.pathSeparator}background.img');
  if (cached.existsSync()) await _showBackground(cached);
  final client = http.Client();
  try {
    final body = await _fetchLimited(client, kLeadBgManifest, 64 * 1024);
    if (body == null) return;
    final j = jsonDecode(utf8.decode(body));
    final images = (j is Map ? j['images'] : null);
    if (images is! List || images.isEmpty) return;
    final urls = images.whereType<String>().where(_isOurUrl).toList();
    if (urls.isEmpty) return;
    final pick = urls[DateTime.now().day % urls.length];
    final img = await _fetchLimited(client, pick, _kLeadBgMaxBytes);
    if (img == null || !_looksLikeImage(img)) return;
    final tmp = File('${cached.path}.part');
    await tmp.writeAsBytes(img, flush: true);
    await tmp.rename(cached.path);
    await _showBackground(cached);
  } catch (e) {
    debugPrint('Lead Desk: background not updated: $e');
  } finally {
    client.close();
  }
}

/// Paints the background picture (or the soft pink-coral wash) behind [child].
Widget leadBackgroundLayer({required Widget child}) {
  return ValueListenableBuilder<File?>(
    valueListenable: leadBackground,
    builder: (context, file, _) {
      final base = Theme.of(context).scaffoldBackgroundColor;
      return Stack(
        fit: StackFit.expand,
        children: [
          if (file != null) ...[
            Image.file(file,
                key: ValueKey(_bgStamp),
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => const SizedBox.shrink()),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [base.withOpacity(0.92), base.withOpacity(0.82)],
                ),
              ),
            ),
          ] else
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x1FCF4DB8), Color(0x1FE37F78)],
                ),
              ),
            ),
          child,
        ],
      );
    },
  );
}
