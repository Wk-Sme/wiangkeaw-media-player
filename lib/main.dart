import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:webview_windows/webview_windows.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:soundfont_kit/soundfont_kit.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const WiangKaewMediaApp());
}

class _KaraokeLine {
  const _KaraokeLine({required this.characters, required this.ticks});
  final List<String> characters;
  final List<int> ticks;
  String get text => characters.join();
}

class _KaraokePoint {
  const _KaraokePoint(this.lineIndex, this.characterIndex, this.tick);
  final int lineIndex;
  final int characterIndex;
  final int tick;
}

class WiangKaewMediaApp extends StatelessWidget {
  const WiangKaewMediaApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'WiangKaew Media Player',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          colorSchemeSeed: const Color(0xFF16B8A6),
          useMaterial3: true,
        ),
        home: const PlayerPage(),
      );
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key});

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player;
  late final VideoController _videoController;
  SoundFontFile? _soundFontFile;
  SoundFontPlayer? _soundFontPlayer;
  MidiPlayer? _midiPlayer;
  StreamSubscription<Duration>? _midiPositionSubscription;
  StreamSubscription<MidiPlaybackEvent>? _midiEventSubscription;
  String? _soundFontPath;

  // Live activity meters for the MIDI mixer. Each indicator stays lit while
  // its note is held, with a short 120 ms tail so short drum hits are visible.
  final Map<String, Set<int>> _midiActiveNotesByIndicator =
      <String, Set<int>>{};
  final Map<String, Timer> _midiActivityTimers = <String, Timer>{};
  StateSetter? _midiMixerDialogRefresh;

  String _midiChannelIndicatorKey(int channel) => 'channel:$channel';
  String _midiDrumIndicatorKey(String group) => 'drum:$group';

  bool _isMidiIndicatorActive(String key) =>
      _midiActiveNotesByIndicator[key]?.isNotEmpty ?? false;

  void _refreshMidiMixerIndicators() {
    if (!mounted) return;
    setState(() {});
    _midiMixerDialogRefresh?.call(() {});
  }

  void _clearMidiMixerActivity() {
    for (final timer in _midiActivityTimers.values) {
      timer.cancel();
    }
    _midiActivityTimers.clear();
    _midiActiveNotesByIndicator.clear();
    _refreshMidiMixerIndicators();
  }

  void _updateMidiActivityIndicator(
    String key,
    int note,
    bool noteOn,
  ) {
    final activeNotes = _midiActiveNotesByIndicator.putIfAbsent(
      key,
      () => <int>{},
    );
    _midiActivityTimers.remove(key)?.cancel();

    if (noteOn) {
      activeNotes.add(note);
      _refreshMidiMixerIndicators();
      return;
    }

    activeNotes.remove(note);
    if (activeNotes.isEmpty) {
      _midiActivityTimers[key] = Timer(
        const Duration(milliseconds: 120),
        () {
          _midiActivityTimers.remove(key);
          _midiActiveNotesByIndicator.remove(key);
          _refreshMidiMixerIndicators();
        },
      );
    } else {
      _refreshMidiMixerIndicators();
    }
  }

  void _handleMidiPlaybackEvent(MidiPlaybackEvent event) {
    if (event.type == MidiPlaybackEventType.seek ||
        event.type == MidiPlaybackEventType.stateChange) {
      _clearMidiMixerActivity();
      return;
    }

    final isNoteOn = event.type == MidiPlaybackEventType.noteOn &&
        event.velocity > 0;
    final isNoteOff = event.type == MidiPlaybackEventType.noteOff ||
        (event.type == MidiPlaybackEventType.noteOn && event.velocity == 0);
    if (!isNoteOn && !isNoteOff) return;

    final channel = event.channel;
    if (channel < 0 || channel >= 16) return;

    _updateMidiActivityIndicator(
      _midiChannelIndicatorKey(channel),
      event.note,
      isNoteOn,
    );

    // The seven drum LEDs follow the same GM note groups as the drum mixer.
    if (channel == 9) {
      _updateMidiActivityIndicator(
        _midiDrumIndicatorKey(_drumGroupForNote(event.note)),
        event.note,
        isNoteOn,
      );
    }
  }

  final List<String> _savedSoundFontPaths = <String>[];
  bool _midiPlaying = false;
  bool _midiCompletionHandled = false;
  Future<void>? _soundFontRestoreTask;
  final List<_KaraokeLine> _karaokeLines = <_KaraokeLine>[];
  final List<_KaraokePoint> _karaokePoints = <_KaraokePoint>[];
  List<MidiLyricSpan> _embeddedMidiLyrics = <MidiLyricSpan>[];
  int _karaokeLineIndex = 0;
  int _karaokeCharacterIndex = -1;
  int _embeddedLyricIndex = -1;
  int _midiKeyShift = 0;
  String _karaokeSongTitle = '';
  String _karaokeArtist = '';
  String _karaokeSourceStatus = 'รอเพลงคาราโอเกะ';
  StreamSubscription<bool>? _completedSubscription;
  late final WebviewController _webviewController;
  final TextEditingController _browserAddressController = TextEditingController();
  final TextEditingController _youtubeSearchController = TextEditingController();
  final TextEditingController _youtubeDirectController = TextEditingController();
  // Karaoke-only local song search (MID/MIDI/KAR in the current list).
  final TextEditingController _karaokeSearchController = TextEditingController();
  Timer? _karaokeSearchDebounce;
  List<Map<String, String>> _karaokeSearchResults = <Map<String, String>>[];
  bool _showKaraokeSearchResults = false;
  bool _karaokeSearchLoading = false;
  Timer? _youtubeSuggestionDebounce;
  List<String> _youtubeSuggestions = <String>[];
  bool _youtubeSuggestionsLoading = false;
  bool _showYouTubeSuggestions = false;
  String _youtubeApiKey = '';
  int _youtubeMode = 0; // 0: normal YouTube browser, 1: API v3 search/player, 2: direct embedded player
  bool _youtubeSearching = false;
  String? _youtubeSearchError;
  List<Map<String, dynamic>> _youtubeResults = []; 
  bool _webviewInitialized = false;
  bool _showBrowser = false;
  bool _youtubeShowingPlayer = false;
  String _youtubeSearchUrl = 'https://www.youtube.com';
  String? _youtubeCurrentVideoId;
  StreamSubscription<dynamic>? _webMessageSubscription;
  HttpServer? _youtubePlayerServer;
  Uri? _youtubePlayerOrigin;
  String _youtubePlaybackStatus = 'พร้อมเล่น';
  String? _youtubeCurrentTitle;

  final List<String> _playlist = [];
  final Map<String, List<String>> _savedPlaylists = {};
  String _activePlaylistName = 'Playlist 1';
  bool _playlistsLoaded = false;
  int _currentIndex = -1;
  String _title = 'ยังไม่ได้เลือกไฟล์';
  String? _currentPath;
  bool _isVideo = false;
  bool _busy = false;
  bool _fullscreen = false;
  bool _youtubeFullscreen = false;
  bool _handlingCompletion = false;
  bool _shuffleEnabled = false;
  int _repeatMode = 0; // 0: off, 1: repeat one, 2: repeat all
  double _playbackRate = 1.0;
  bool _eqEnabled = true;
  double _volume = 80.0;
  String _selectedPreset = 'Flat';
  final List<double> _eqGains = List<double>.filled(10, 0.0);
  // Per-MIDI-channel mixer levels (0..100); channel 10 is the GM percussion channel.
  final List<double> _midiMixerLevels = List<double>.filled(16, 100.0);
  final List<bool> _midiMixerMuted = List<bool>.filled(16, false);

  // Separate velocity trims for General MIDI percussion note families.
  // These are applied to NoteOn events on MIDI channel 10 before sequencing.
  static const List<String> _midiDrumGroupOrder = <String>[
    'kick', 'snare', 'clap', 'hihat', 'tom', 'cymbal', 'other',
  ];
  static const Map<String, String> _midiDrumGroupLabels = <String, String>{
    'kick': 'กระเดื่อง (Kick)',
    'snare': 'สแนร์ (Snare)',
    'clap': 'แคลป (Clap)',
    'hihat': 'ไฮแฮต (Hi-Hat)',
    'tom': 'ทอม (Tom)',
    'cymbal': 'ฉาบ (Cymbal)',
    'other': 'เพอร์คัสชันอื่น',
  };
  final Map<String, double> _midiDrumLevels = <String, double>{
    'kick': 50.0,
    'snare': 45.0,
    'clap': 40.0,
    'hihat': 35.0,
    'tom': 45.0,
    'cymbal': 35.0,
    'other': 40.0,
  };
  static const Map<String, List<double>> _eqPresets = {
    'Natural Hi-Fi': [-0.5, 0.5, 0.5, 0.0, 0.3, 0.5, 0.3, 0.0, -0.5, -1.0],
    'Studio Vocal': [-1.0, -0.5, 0.0, 0.5, 1.0, 1.5, 1.0, 0.3, -0.5, -1.0],
    'Audiophile': [1.0, 1.0, 0.5, -0.3, 0.0, 0.5, 1.0, 1.0, 0.5, 0.0],
    'Flat': [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  };
  static const List<int> _eqFrequencies = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];

  @override
  void initState() {
    super.initState();
    _player = Player();
    _player.setVolume(_volume);
    _videoController = VideoController(_player);
    _webviewController = WebviewController();
    _browserAddressController.text = 'https://www.youtube.com';
    unawaited(_loadSavedPlaylists());
    unawaited(_loadSavedYouTubeApiKey());
    _soundFontRestoreTask = _restoreSavedSoundFont();
    unawaited(_soundFontRestoreTask!);
    unawaited(_initializeWebView());
    _completedSubscription = _player.stream.completed.listen((completed) {
      if (completed && !_handlingCompletion) {
        _handlingCompletion = true;
        _playNext(automatic: true).whenComplete(() {
          _handlingCompletion = false;
        });
      }
    });
  }



  // Local HTTP origin gives the YouTube iframe a Referer identity in WebView2.
  Future<void> _startYouTubePlayerServer() async {
    if (_youtubePlayerServer != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _youtubePlayerServer = server;
    _youtubePlayerOrigin = Uri(scheme: 'http', host: '127.0.0.1', port: server.port);

    server.listen((request) async {
      if (request.uri.path != '/player') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final videoId = request.uri.queryParameters['v'] ?? '';
      if (!RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(videoId)) {
        request.response
          ..statusCode = HttpStatus.badRequest
          ..headers.contentType = ContentType.text
          ..write('Invalid YouTube video ID');
        await request.response.close();
        return;
      }
      final origin = 'http://${_youtubePlayerOrigin!.host}:${_youtubePlayerOrigin!.port}';
      final html = '''
<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="strict-origin-when-cross-origin">
<title>WiangKaew YouTube Player</title>
<style>html,body{margin:0;width:100%;height:100%;background:#000;overflow:hidden}
#player{position:absolute;inset:0;width:100%;height:100%}</style>
</head><body><div id="player"></div><script>
function sendToFlutter(payload){
  try{if(window.chrome&&window.chrome.webview){
    window.chrome.webview.postMessage(JSON.stringify(payload));
  }}catch(_){}
}
function onYouTubeIframeAPIReady(){
  window.wkPlayer=new YT.Player('player',{
    width:'100%',height:'100%',videoId:'$videoId',
    playerVars:{autoplay:1,playsinline:1,rel:0,enablejsapi:1,origin:'$origin'},
    events:{
      onReady:function(){sendToFlutter({type:'wk_player_state',state:'พร้อมเล่น'});},
      onStateChange:function(e){
        const labels={'-1':'กำลังเตรียมวิดีโอ','0':'จบวิดีโอ','1':'กำลังเล่น',
          '2':'หยุดชั่วคราว','3':'กำลังโหลด','5':'พร้อมเล่น'};
        sendToFlutter({type:'wk_player_state',state:labels[String(e.data)]||'กำลังเล่น'});
      },
      onError:function(e){sendToFlutter({type:'wk_player_error',code:e.data});}
    }
  });
}
const api=document.createElement('script');
api.src='https://www.youtube.com/iframe_api';
document.head.appendChild(api);
</script></body></html>
''';
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..headers.set('Cache-Control', 'no-store')
        ..headers.set('Referrer-Policy', 'strict-origin-when-cross-origin')
        ..write(html);
      await request.response.close();
    });
  }

  Future<void> _initializeWebView() async {
    try {
      await _startYouTubePlayerServer();
      await _webviewController.initialize();
      await _webviewController.setPopupWindowPolicy(
        WebviewPopupWindowPolicy.deny,
      );

      _webMessageSubscription = _webviewController.webMessage.listen(
        _handleYouTubeWebMessage,
      );

      if (!mounted) return;
      setState(() => _webviewInitialized = true);
      await _webviewController.loadUrl('https://www.youtube.com');
    } catch (e) {
      if (mounted) {
        _message('เริ่มต้น YouTube Player ไม่สำเร็จ: $e');
      }
    }
  }


  void _handleYouTubeWebMessage(dynamic message) {
    try {
      dynamic data = message;
      if (data is String) data = jsonDecode(data);
      if (data is! Map) return;
      if (data['type'] == 'wk_play_youtube') {
        final videoId = data['videoId']?.toString() ?? '';
        if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(videoId)) {
          unawaited(_playYouTubeVideo(videoId));
        }
      } else if (data['type'] == 'wk_player_state') {
        final state = data['state']?.toString() ?? '';
        if (mounted && state.isNotEmpty) setState(() => _youtubePlaybackStatus = state);
      } else if (data['type'] == 'wk_player_error') {
        final code = data['code']?.toString() ?? 'unknown';
        if (mounted) {
          setState(() => _youtubePlaybackStatus = 'YouTube Error $code');
          _message('YouTube เล่นวิดีโอนี้ไม่ได้ (Error $code) วิดีโออาจจำกัดการฝัง');
        }
      }
    } catch (_) {
      // Ignore unrelated WebView messages.
    }
  }


  Future<void> _playYouTubeVideo(String videoId, {String? title}) async {
    if (!_webviewInitialized || _youtubePlayerOrigin == null) {
      _message('YouTube Player กำลังเริ่มต้น กรุณารอสักครู่');
      return;
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(videoId)) {
      _message('YouTube Video ID ไม่ถูกต้อง');
      return;
    }
    try {
      await _pauseLocalPlaybackForYouTube();
      if (mounted) {
        setState(() {
          _youtubeCurrentVideoId = videoId;
          _youtubeCurrentTitle = title;
          _youtubePlaybackStatus = 'กำลังเปิดวิดีโอ';
          _youtubeShowingPlayer = true;
        });
      }
      final playerUri = _youtubePlayerOrigin!
          .replace(path: '/player', queryParameters: {'v': videoId});
      await _webviewController.loadUrl(playerUri.toString());
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      await _setYouTubeWebViewVolume(_volume);
    } catch (e) {
      _message('เปิดวิดีโอ YouTube ไม่สำเร็จ: $e');
    }
  }

  Future<void> _setYouTubeWebViewVolume(double value) async {
    if (!_webviewInitialized || !_youtubeShowingPlayer) return;
    try {
      final volume = value.round().clamp(0, 100);
      await _webviewController.executeScript("""
        (() => {
          if (window.wkPlayer && typeof window.wkPlayer.setVolume === 'function') {
            window.wkPlayer.setVolume($volume);
            return true;
          }
          return false;
        })();
      """);
    } catch (_) {
      // The IFrame API may not be ready yet; playback itself is unaffected.
    }
  }

  Future<void> _returnToYouTubeSearch() async {
    if (!_webviewInitialized) return;
    try {
      setState(() {
        _youtubeShowingPlayer = false;
        _youtubeCurrentVideoId = null;
      });
      if (_youtubeMode != 1) {
        await _webviewController.loadUrl(_youtubeSearchUrl);
      }
    } catch (e) {
      _message('กลับไปหน้าค้นหา YouTube ไม่สำเร็จ: $e');
    }
  }

  // Pause both local playback engines before entering any YouTube mode.
  // MIDI uses its own SoundFont player, so pausing media_kit alone is not enough.
  Future<void> _pauseLocalPlaybackForYouTube() async {
    final midi = _midiPlayer;
    if (midi != null) {
      try {
        await midi.pause();
      } catch (_) {
        // If pause is unavailable for the current MIDI state, stop it as a
        // fallback so it cannot continue underneath YouTube.
        try {
          await midi.stop();
        } catch (_) {}
      }
      if (mounted) setState(() => _midiPlaying = false);
    }
    try {
      await _player.pause();
    } catch (_) {}
  }

  Future<void> _openYouTube() async {
    await _pauseLocalPlaybackForYouTube();
    _browserAddressController.text = 'https://www.youtube.com';
    _youtubeSearchUrl = 'https://www.youtube.com';
    if (!_webviewInitialized) {
      _message('YouTube กำลังเริ่มต้น กรุณารอสักครู่');
      return;
    }
    setState(() {
      _youtubeShowingPlayer = false;
      _youtubeCurrentVideoId = null;
    });
    await _webviewController.loadUrl(_youtubeSearchUrl);
  }

  void _onYouTubeSearchChanged(String value) {
    _youtubeSuggestionDebounce?.cancel();
    final query = value.trim();
    if (query.isEmpty) {
      if (mounted) {
        setState(() {
          _youtubeSuggestions = <String>[];
          _showYouTubeSuggestions = false;
          _youtubeSuggestionsLoading = false;
        });
      }
      return;
    }
    _youtubeSuggestionDebounce = Timer(const Duration(milliseconds: 280), () {
      _fetchYouTubeSuggestions(query);
    });
  }

  Future<void> _fetchYouTubeSuggestions(String query) async {
    if (!mounted) return;
    setState(() => _youtubeSuggestionsLoading = true);
    try {
      final uri = Uri.https('suggestqueries.google.com', '/complete/search', {
        'client': 'firefox',
        'ds': 'yt',
        'q': query,
      });
      final response = await http.get(uri).timeout(const Duration(seconds: 5));
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      final raw = decoded is List && decoded.length > 1 && decoded[1] is List
          ? decoded[1] as List
          : const <dynamic>[];
      final suggestions = raw
          .whereType<String>()
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toSet()
          .take(8)
          .toList();
      if (!mounted || _youtubeSearchController.text.trim() != query) return;
      setState(() {
        _youtubeSuggestions = suggestions;
        _showYouTubeSuggestions = suggestions.isNotEmpty;
        _youtubeSuggestionsLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _youtubeSuggestions = <String>[];
        _showYouTubeSuggestions = false;
        _youtubeSuggestionsLoading = false;
      });
      debugPrint('YouTube suggestions unavailable: $e');
    }
  }

  void _selectYouTubeSuggestion(String suggestion, {required bool browserMode}) {
    _youtubeSuggestionDebounce?.cancel();
    _youtubeSearchController.text = suggestion;
    _youtubeSearchController.selection = TextSelection.collapsed(
      offset: suggestion.length,
    );
    setState(() {
      _showYouTubeSuggestions = false;
      _youtubeSuggestions = <String>[];
    });
    if (browserMode || _youtubeMode == 0) {
      _searchYouTubeInBrowser(suggestion);
    } else {
      _searchYouTube(suggestion);
    }
  }

  Widget _buildYouTubeSuggestions({required bool browserMode}) {
    if (!_showYouTubeSuggestions || _youtubeSuggestions.isEmpty) {
      return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.only(top: 4),
      constraints: const BoxConstraints(maxHeight: 220),
      decoration: BoxDecoration(
        color: const Color(0xFF202936),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF425064)),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 12, offset: Offset(0, 5)),
        ],
      ),
      child: ListView.separated(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemCount: _youtubeSuggestions.length,
        separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white12),
        itemBuilder: (context, index) {
          final suggestion = _youtubeSuggestions[index];
          return ListTile(
            dense: true,
            leading: const Icon(Icons.music_note, color: Color(0xFF36D69A), size: 20),
            title: Text(suggestion, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: const Icon(Icons.north_west, size: 16, color: Colors.white54),
            onTap: () => _selectYouTubeSuggestion(
              suggestion,
              browserMode: browserMode,
            ),
          );
        },
      ),
    );
  }

  Future<void> _searchYouTubeInBrowser(String query) async {
    await _pauseLocalPlaybackForYouTube();
    final value = query.trim();
    if (value.isEmpty) {
      _message('กรุณาพิมพ์ชื่อเพลงหรือศิลปินที่ต้องการค้นหา');
      return;
    }
    if (!_webviewInitialized) {
      _message('YouTube กำลังเริ่มต้น กรุณารอสักครู่');
      return;
    }
    final uri = Uri.https('www.youtube.com', '/results', {
      'search_query': value,
    });
    _browserAddressController.text = uri.toString();
    _youtubeSearchUrl = uri.toString();
    try {
      await _webviewController.loadUrl(uri.toString());
    } catch (e) {
      _message('ค้นหาบน YouTube ไม่สำเร็จ: $e');
    }
  }

  Future<void> _searchYouTube(String query) async {
    await _pauseLocalPlaybackForYouTube();
    final value = query.trim();
    if (value.isEmpty) {
      _message('กรุณาพิมพ์ชื่อเพลงหรือศิลปินที่ต้องการค้นหา');
      return;
    }
    if (_youtubeApiKey.trim().isEmpty) {
      _message('กรุณาใส่ YouTube Data API v3 Key ก่อนค้นหา');
      await _showYouTubeApiKeyDialog();
      return;
    }
    if (mounted) {
      setState(() {
        _youtubeSearching = true;
        _youtubeSearchError = null;
        _youtubeResults = [];
        _youtubeShowingPlayer = false;
        _youtubeCurrentVideoId = null;
      });
    }
    try {
      final uri = Uri.https('www.googleapis.com', '/youtube/v3/search', {
        'part': 'snippet',
        'type': 'video',
        'maxResults': '20',
        'q': value,
        'key': _youtubeApiKey.trim(),
        'safeSearch': 'moderate',
      });
      final response = await http.get(uri).timeout(const Duration(seconds: 20));
      final body = jsonDecode(response.body);
      if (response.statusCode != 200) {
        final message = body is Map
            ? (body['error']?['message']?.toString() ?? 'HTTP ${response.statusCode}')
            : 'HTTP ${response.statusCode}';
        throw Exception(message);
      }
      final items = (body['items'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .where((item) => (item['id']?['videoId'] ?? '').toString().isNotEmpty)
          .toList();
      if (!mounted) return;
      setState(() => _youtubeResults = items);
      if (items.isEmpty) _message('ไม่พบวิดีโอที่ตรงกับคำค้นหา');
    } catch (e) {
      if (mounted) {
        setState(() => _youtubeSearchError = e.toString());
        _message('ค้นหา YouTube ไม่สำเร็จ: $e');
      }
    } finally {
      if (mounted) setState(() => _youtubeSearching = false);
    }
  }

  // Load the YouTube Data API key saved on this Windows computer.
  Future<void> _loadSavedYouTubeApiKey() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedKey = prefs.getString('youtube_data_api_v3_key') ?? '';
      if (!mounted) return;
      setState(() => _youtubeApiKey = savedKey.trim());
    } catch (e) {
      debugPrint('Could not load saved YouTube API key: $e');
    }
  }

  Future<void> _showYouTubeApiKeyDialog() async {
    final controller = TextEditingController(text: _youtubeApiKey);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('YouTube Data API v3 Key'),
        content: SizedBox(
          width: 460,
          child: TextField(
            controller: controller,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'API Key',
              hintText: 'วาง Google API Key ที่นี่',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('ยกเลิก'),
          ),
          FilledButton(
            onPressed: () async {
              final newKey = controller.text.trim();
              try {
                final prefs = await SharedPreferences.getInstance();
                if (newKey.isEmpty) {
                  await prefs.remove('youtube_data_api_v3_key');
                } else {
                  await prefs.setString('youtube_data_api_v3_key', newKey);
                }
                if (!mounted || !dialogContext.mounted) return;
                setState(() => _youtubeApiKey = newKey);
                Navigator.pop(dialogContext);
                _message(newKey.isEmpty
                    ? 'ลบ API Key ที่บันทึกไว้แล้ว'
                    : 'บันทึก API Key ในเครื่องแล้ว เปิดโปรแกรมครั้งต่อไปไม่ต้องกรอกใหม่');
              } catch (e) {
                if (dialogContext.mounted) {
                  _message('บันทึก API Key ไม่สำเร็จ: $e');
                }
              }
            },
            child: const Text('บันทึก'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> _playDirectYouTubeEntry() async {
    final raw = _youtubeDirectController.text.trim();
    if (raw.isEmpty) {
      _message('กรุณาใส่ YouTube Video ID หรือ URL');
      return;
    }
    String? videoId;
    if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(raw)) {
      videoId = raw;
    } else {
      final uri = Uri.tryParse(raw);
      if (uri != null) {
        videoId = uri.queryParameters['v'];
        if ((videoId == null || videoId.isEmpty) && uri.host.endsWith('youtu.be')) {
          videoId = uri.pathSegments.isNotEmpty ? uri.pathSegments.first : null;
        }
        if ((videoId == null || videoId.isEmpty) && uri.pathSegments.length >= 2 &&
            uri.pathSegments.first == 'embed') {
          videoId = uri.pathSegments[1];
        }
      }
    }
    if (videoId == null || !RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(videoId)) {
      _message('ไม่พบ Video ID ที่ถูกต้องใน URL');
      return;
    }
    await _playYouTubeVideo(videoId);
  }

  Widget _buildYouTubeResults({bool compact = false}) {
    if (_youtubeSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_youtubeSearchError != null) {
      return Center(child: Text(_youtubeSearchError!, textAlign: TextAlign.center));
    }
    if (_youtubeResults.isEmpty) {
      return const Center(
        child: Text('ค้นหาเพลงเพื่อแสดงรายการวิดีโอ', style: TextStyle(color: Colors.white54)),
      );
    }
    return ListView.separated(
      itemCount: _youtubeResults.length,
      separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white12),
      itemBuilder: (context, index) {
        final item = _youtubeResults[index];
        final snippet = Map<String, dynamic>.from(item['snippet'] as Map? ?? const {});
        final videoId = item['id']?['videoId']?.toString() ?? '';
        final title = snippet['title']?.toString() ?? 'Untitled video';
        final channel = snippet['channelTitle']?.toString() ?? '';
        final thumbnails = snippet['thumbnails'] as Map?;
        final medium = thumbnails?['medium'] as Map?;
        final thumb = medium?['url']?.toString();
        return ListTile(
          dense: compact,
          leading: thumb == null
              ? const Icon(Icons.video_library_outlined)
              : Image.network(thumb, width: compact ? 76 : 112, height: compact ? 44 : 64,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.video_library_outlined)),
          title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(channel, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.play_circle_outline, color: Color(0xFF16B8A6)),
          onTap: () => _playYouTubeVideo(videoId, title: title),
        );
      },
    );
  }

  Widget _buildYouTubeSearchBar() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (_youtubeShowingPlayer)
                IconButton(
                  tooltip: 'กลับไปผลการค้นหา',
                  onPressed: _returnToYouTubeSearch,
                  icon: const Icon(Icons.arrow_back),
                ),
              const Icon(Icons.smart_display, color: Color(0xFF16B8A6)),
              const SizedBox(width: 8),
              const Text('YOUTUBE MODE'),
              const SizedBox(width: 12),
              Expanded(
                child: DropdownButtonFormField<int>(
                  value: _youtubeMode,
                  isDense: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('YouTube ปกติ (Browser)')),
                    DropdownMenuItem(value: 1, child: Text('ค้นหา + เล่นผ่าน API v3')),
                    DropdownMenuItem(value: 2, child: Text('Embedded Player อย่างเดียว')),
                  ],
                  onChanged: (value) async {
                    if (value == null) return;
                    setState(() {
                      _youtubeMode = value;
                      _youtubeShowingPlayer = false;
                      _youtubeCurrentVideoId = null;
                      _youtubeCurrentTitle = null;
                      _youtubeResults = [];
                      _youtubeSearchError = null;
                    });
                    if (value == 0) {
                      await _openYouTube();
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: 'ตั้งค่า YouTube API Key',
                onPressed: _showYouTubeApiKeyDialog,
                icon: const Icon(Icons.key),
              ),
            ],
          ),
          if (_youtubeMode != 0) ...[
            const SizedBox(height: 8),
            if (_youtubeMode == 2)
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _youtubeDirectController,
                      textInputAction: TextInputAction.go,
                      onSubmitted: (_) => _playDirectYouTubeEntry(),
                      decoration: const InputDecoration(
                        hintText: 'วาง YouTube URL หรือ Video ID',
                        prefixIcon: Icon(Icons.link),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _playDirectYouTubeEntry,
                    child: const Text('เล่น'),
                  ),
                ],
              )
            else
              Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        TextField(
                          controller: _youtubeSearchController,
                          textInputAction: TextInputAction.search,
                          onChanged: _onYouTubeSearchChanged,
                          onTap: () {
                            if (_youtubeSuggestions.isNotEmpty) {
                              setState(() => _showYouTubeSuggestions = true);
                            }
                          },
                          onSubmitted: (value) {
                            setState(() => _showYouTubeSuggestions = false);
                            _searchYouTube(value);
                          },
                          decoration: InputDecoration(
                            hintText: 'พิมพ์ชื่อเพลง / นักร้อง แล้วเลือกคำแนะนำ',
                            prefixIcon: const Icon(Icons.search),
                            suffixIcon: _youtubeSuggestionsLoading
                                ? const Padding(
                                    padding: EdgeInsets.all(12),
                                    child: SizedBox(width: 16, height: 16,
                                      child: CircularProgressIndicator(strokeWidth: 2)),
                                  )
                                : null,
                            isDense: true,
                            border: const OutlineInputBorder(),
                          ),
                        ),
                        _buildYouTubeSuggestions(browserMode: false),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _youtubeSearching
                        ? null
                        : () => _searchYouTube(_youtubeSearchController.text),
                    child: const Text('ค้นหา'),
                  ),
                ],
              ),
            if (_youtubeMode == 1 && _youtubeApiKey.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 5),
                child: Text(
                  'ยังไม่ได้ใส่ API Key — กดไอคอนกุญแจเพื่อตั้งค่า',
                  style: TextStyle(fontSize: 11, color: Colors.orangeAccent),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildBrowser() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'ย้อนกลับ',
                onPressed: !_webviewInitialized
                    ? null
                    : () => _webviewController.goBack(),
                icon: const Icon(Icons.arrow_back),
              ),
              IconButton(
                tooltip: 'ไปข้างหน้า',
                onPressed: !_webviewInitialized
                    ? null
                    : () => _webviewController.goForward(),
                icon: const Icon(Icons.arrow_forward),
              ),
              IconButton(
                tooltip: 'รีเฟรช',
                onPressed: !_webviewInitialized
                    ? null
                    : () => _webviewController.reload(),
                icon: const Icon(Icons.refresh),
              ),
              Expanded(
                child: TextField(
                  controller: _browserAddressController,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  onSubmitted: (_) => _openBrowserUrl(),
                  decoration: InputDecoration(
                    hintText: 'ใส่ URL เว็บไซต์ เช่น youtube.com',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _openBrowserUrl,
                child: const Text('ไป'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: _youtubeSearchController,
                      decoration: InputDecoration(
                        hintText: 'พิมพ์ชื่อเพลง / นักร้อง เพื่อค้นหา',
                        isDense: true,
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _youtubeSuggestionsLoading
                            ? const Padding(
                                padding: EdgeInsets.all(12),
                                child: SizedBox(width: 16, height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2)),
                              )
                            : null,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                      ),
                      textInputAction: TextInputAction.search,
                      onChanged: _onYouTubeSearchChanged,
                      onTap: () {
                        if (_youtubeSuggestions.isNotEmpty) {
                          setState(() => _showYouTubeSuggestions = true);
                        }
                      },
                      onSubmitted: (value) {
                        setState(() => _showYouTubeSuggestions = false);
                        _searchYouTubeInBrowser(value);
                      },
                    ),
                    _buildYouTubeSuggestions(browserMode: true),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: () => _searchYouTubeInBrowser(_youtubeSearchController.text),
                icon: const Icon(Icons.search),
                label: const Text('ค้นหา'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Container(
              width: double.infinity,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white12),
              ),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: !_webviewInitialized
                        ? const Center(child: CircularProgressIndicator())
                        : Webview(_webviewController),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: IconButton.filled(
                      tooltip: 'ขยาย YouTube เต็มหน้าจอ',
                      onPressed: !_webviewInitialized
                          ? null
                          : () => setState(() => _youtubeFullscreen = true),
                      icon: const Icon(Icons.fullscreen),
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

  Future<void> _openBrowserUrl() async {
    await _pauseLocalPlaybackForYouTube();
    if (!_webviewInitialized) {
      _message('เบราว์เซอร์กำลังเริ่มต้น กรุณารอสักครู่');
      return;
    }

    var raw = _browserAddressController.text.trim();
    if (raw.isEmpty) {
      _message('กรุณากรอก URL ที่ต้องการเปิด');
      return;
    }

    // Allow users to enter youtube.com without manually typing https://.
    if (!raw.contains('://')) {
      raw = 'https://$raw';
    }

    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      _message('URL ไม่ถูกต้อง กรุณาใช้ที่อยู่เว็บไซต์ http หรือ https');
      return;
    }

    try {
      await _webviewController.loadUrl(uri.toString());
      if (!mounted) return;
      setState(() {
        _youtubeShowingPlayer = false;
        _youtubeCurrentVideoId = null;
      });
    } catch (e) {
      _message('เปิดเว็บไซต์ไม่สำเร็จ: $e');
    }
  }

  Future<void> _setPlayerVolume(double value) async {
    final nextVolume = value.clamp(0.0, 100.0).toDouble();

    // Update the slider immediately while the user is dragging it.
    if (mounted) {
      setState(() => _volume = nextVolume);
    }

    // Control the actual MIDI channel buses through soundfont_kit's
    // public MidiPlayer API. Do not write to channels[i].volume directly:
    // the channel state is not the reliable live-bus control path.
    final midi = _midiPlayer;
    if (midi != null) {
      for (var i = 0; i < 16; i++) {
        midi.setChannelVolume(
          i,
          nextVolume / 100.0 * (_midiMixerLevels[i] / 100.0),
        );
        midi.setChannelMute(i, _midiMixerMuted[i]);
      }
    }

    // Control MP3/MP4 playback through media_kit.
    try {
      await _player.setVolume(nextVolume);
    } catch (e) {
      _message('ปรับระดับเสียง MP3/MP4 ไม่สำเร็จ: $e');
    }

    // YouTube is inside WebView, so control its HTML5 video element separately.
    // This changes playback volume only; it does not remove or bypass ads.
    await _setYouTubeWebViewVolume(nextVolume);
  }

  static const String _savedPlaylistsKey = 'wk_saved_audio_video_playlists_v1';
  static const String _activePlaylistKey = 'wk_active_audio_video_playlist_v1';

  Future<void> _loadSavedPlaylists() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_savedPlaylistsKey);
      final loaded = <String, List<String>>{};
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.key is String && entry.value is List) {
              loaded[entry.key as String] = (entry.value as List)
                  .whereType<String>()
                  .where((path) => path.isNotEmpty)
                  .toList();
            }
          }
        }
      }

      final savedActive = prefs.getString(_activePlaylistKey);
      final active = savedActive != null && loaded.containsKey(savedActive)
          ? savedActive
          : (loaded.keys.isNotEmpty ? loaded.keys.first : 'Playlist 1');
      loaded.putIfAbsent(active, () => <String>[]);

      if (!mounted) return;
      setState(() {
        _savedPlaylists
          ..clear()
          ..addAll(loaded);
        _activePlaylistName = active;
        _playlist
          ..clear()
          ..addAll(loaded[active] ?? const <String>[]);
        _currentIndex = -1;
        _currentPath = null;
        _title = 'ยังไม่ได้เลือกไฟล์';
        _isVideo = false;
        _playlistsLoaded = true;
      });
      await _savePlaylists();
    } catch (e) {
      if (mounted) {
        setState(() => _playlistsLoaded = true);
        _message('โหลด Playlist ที่บันทึกไว้ไม่สำเร็จ: $e');
      }
    }
  }

  Future<void> _savePlaylists() async {
    if (!_playlistsLoaded) return;
    _savedPlaylists[_activePlaylistName] = List<String>.from(_playlist);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_savedPlaylistsKey, jsonEncode(_savedPlaylists));
      await prefs.setString(_activePlaylistKey, _activePlaylistName);
    } catch (e) {
      _message('บันทึก Playlist ไม่สำเร็จ: $e');
    }
  }

  Future<void> _switchPlaylist(String name) async {
    if (name == _activePlaylistName || !_savedPlaylists.containsKey(name)) return;
    await _stopMidiPlayback();
    await _player.stop();
    final files = List<String>.from(_savedPlaylists[name] ?? const <String>[]);
    if (!mounted) return;
    setState(() {
      _savedPlaylists[_activePlaylistName] = List<String>.from(_playlist);
      _activePlaylistName = name;
      _playlist
        ..clear()
        ..addAll(files);
      _currentIndex = -1;
      _currentPath = null;
      _title = 'ยังไม่ได้เลือกไฟล์';
      _isVideo = false;
      _fullscreen = false;
    });
    await _savePlaylists();
  }

  Future<void> _createPlaylist() async {
    var number = 1;
    while (_savedPlaylists.containsKey('Playlist $number')) {
      number++;
    }
    final name = 'Playlist $number';
    _savedPlaylists[_activePlaylistName] = List<String>.from(_playlist);
    _savedPlaylists[name] = <String>[];
    await _stopMidiPlayback();
    await _player.stop();
    if (!mounted) return;
    setState(() {
      _activePlaylistName = name;
      _playlist.clear();
      _currentIndex = -1;
      _currentPath = null;
      _title = 'ยังไม่ได้เลือกไฟล์';
      _isVideo = false;
      _fullscreen = false;
    });
    await _savePlaylists();
    _message('สร้าง $name แล้ว');
  }


  // NCN/Nick Karaoke .LYR files are commonly Windows-874 / TIS-620.
  // Decode the Thai code page directly so no extra package is required.
  String _decodeThaiLyrics(List<int> bytes) {
    // NCN .LYR files use the Windows-874 / TIS-620 Thai byte layout.
    // Important: bytes E0-EF are the leading Thai vowels/upper Thai range
    // U+0E40..U+0E4F, not U+0E30..U+0E3A. The previous mapping duplicated
    // Thai vowels and corrupted the lyric text shown on screen.
    const windows874Extension = <int, int>{
      0x80: 0x20ac, // €
      0x82: 0x201a,
      0x83: 0x0192,
      0x84: 0x201e,
      0x85: 0x2026,
      0x86: 0x2020,
      0x87: 0x2021,
      0x88: 0x02c6,
      0x89: 0x2030,
      0x8a: 0x0160,
      0x8b: 0x2039,
      0x8c: 0x0152,
      0x8e: 0x017d,
      0x91: 0x2018,
      0x92: 0x2019,
      0x93: 0x201c,
      0x94: 0x201d,
      0x95: 0x2022,
      0x96: 0x2013,
      0x97: 0x2014,
      0x98: 0x02dc,
      0x99: 0x2122,
      0x9a: 0x0161,
      0x9b: 0x203a,
      0x9c: 0x0153,
      0x9e: 0x017e,
      0x9f: 0x0178,
    };

    final codePoints = <int>[];
    for (final raw in bytes) {
      final b = raw & 0xff;
      if (b <= 0x7f) {
        codePoints.add(b);
      } else if (b >= 0xa1 && b <= 0xda) {
        codePoints.add(0x0e01 + (b - 0xa1));
      } else if (b == 0xdf) {
        codePoints.add(0x0e3f);
      } else if (b >= 0xe0 && b <= 0xef) {
        codePoints.add(0x0e40 + (b - 0xe0));
      } else if (b >= 0xf0 && b <= 0xf9) {
        codePoints.add(0x0e50 + (b - 0xf0));
      } else if (b == 0xfa) {
        codePoints.add(0x0e5a);
      } else if (b == 0xfb) {
        codePoints.add(0x0e5b);
      } else if (b == 0xa0) {
        codePoints.add(0x00a0);
      } else if (windows874Extension.containsKey(b)) {
        codePoints.add(windows874Extension[b]!);
      } else if (b == 0x0d || b == 0x0a || b == 0x09) {
        codePoints.add(b);
      } else {
        // Undefined bytes in Windows-874 are kept as replacement characters
        // rather than silently being interpreted as unrelated Thai letters.
        codePoints.add(0xfffd);
      }
    }
    return String.fromCharCodes(codePoints);
  }

  bool _isCombiningMark(int rune) {
    return (rune >= 0x0e31 && rune <= 0x0e3a) ||
        (rune >= 0x0e47 && rune <= 0x0e4e) ||
        (rune >= 0x0300 && rune <= 0x036f);
  }

  List<String> _splitKaraokeCharacters(String line) {
    final runes = line.runes.toList();
    final result = <String>[];
    var i = 0;
    while (i < runes.length) {
      final cluster = <int>[runes[i++]];
      while (i < runes.length && _isCombiningMark(runes[i])) {
        cluster.add(runes[i++]);
      }
      result.add(String.fromCharCodes(cluster));
    }
    return result;
  }

  Future<File?> _findNcnCompanion(
    String midiPath,
    String folderName,
    String extension,
  ) async {
    final normalized = midiPath.replaceAll('\\', Platform.pathSeparator)
        .replaceAll('/', Platform.pathSeparator);
    final parts = normalized.split(Platform.pathSeparator)
      ..removeWhere((part) => part.isEmpty);
    final fileName = parts.isNotEmpty ? parts.last : '';
    final stem = fileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final songFolderIndex = parts.lastIndexWhere(
      (part) => part.toLowerCase() == 'song',
    );

    // NCN libraries normally store the three matching files in sibling trees:
    // NCN/Song/0/name.mid, NCN/Lyrics/0/name.lyr, NCN/Cursor/0/name.cur.
    if (songFolderIndex >= 0 && songFolderIndex + 1 < parts.length) {
      final root = parts.take(songFolderIndex).toList();
      final subFolder = parts[songFolderIndex + 1];
      final candidatePath = <String>[
        ...root,
        folderName,
        subFolder,
        '$stem.$extension',
      ].join(Platform.pathSeparator);
      final candidate = File(candidatePath);
      if (await candidate.exists()) return candidate;
    }

    // Also support portable NCN sets where all three files sit beside the MIDI.
    // Rebuild the path using the actual MIDI directory rather than relying on
    // the current working directory.
    final separator = normalized.lastIndexOf(Platform.pathSeparator);
    final sameFolderPath = separator < 0
        ? '$stem.$extension'
        : '${normalized.substring(0, separator + 1)}$stem.$extension';
    final adjacent = File(sameFolderPath);
    if (await adjacent.exists()) return adjacent;
    return null;
  }

  Future<void> _loadKaraokeSidecars(String midiPath, MidiPlayer midiPlayer) async {
    _karaokeLines.clear();
    _karaokePoints.clear();
    _embeddedMidiLyrics = midiPlayer.timeline?.lyrics
            .where((item) => item.type == MidiLyricType.lyric)
            .toList() ??
        <MidiLyricSpan>[];
    _karaokeLineIndex = 0;
    _karaokeCharacterIndex = -1;
    _embeddedLyricIndex = -1;
    _karaokeSongTitle = '';
    _karaokeArtist = '';

    final lyricFile = await _findNcnCompanion(midiPath, 'Lyrics', 'lyr');
    final cursorFile = await _findNcnCompanion(midiPath, 'Cursor', 'cur');

    if (lyricFile != null && cursorFile != null) {
      try {
        final lyricText = _decodeThaiLyrics(await lyricFile.readAsBytes())
            .replaceAll('\r', '');
        final lines = lyricText.split('\n');
        if (lines.isNotEmpty) _karaokeSongTitle = lines[0].trim();
        if (lines.length > 1) _karaokeArtist = lines[1].trim();

        final cursorBytes = await cursorFile.readAsBytes();
        final cursorTicks = <int>[];
        for (var i = 0; i + 1 < cursorBytes.length; i += 2) {
          final low = cursorBytes[i];
          final high = cursorBytes[i + 1];
          // NCN stores little-endian WORD values. A high byte of 0xFF is
          // a reserved/end marker and is ignored (not treated as a tick).
          if (high == 0xff) continue;
          cursorTicks.add(low | (high << 8));
        }

        var cursorIndex = 0;
        var previousCursorTick = 0;
        // NCN's first four text lines are header/delimiter; lyric data starts
        // on line 5. The CUR stream contains one timing entry for each line
        // break marker AND each lyric character (including Thai vowel/tone
        // marks). Consume the line marker first; otherwise every character is
        // shifted by one timing entry and the drift grows on every lyric line.
        for (final rawLine in lines.skip(4)) {
          var lineStartTick = previousCursorTick;
          if (cursorIndex < cursorTicks.length) {
            lineStartTick = cursorTicks[cursorIndex++];
          }
          if (lineStartTick < previousCursorTick) {
            lineStartTick = previousCursorTick;
          }
          previousCursorTick = lineStartTick;

          final graphemes = _splitKaraokeCharacters(rawLine);
          final lineTicks = <int>[];
          final visibleCharacters = <String>[];
          for (final grapheme in graphemes) {
            final runeCount = grapheme.runes.length;
            var tick = lineTicks.isEmpty ? lineStartTick : lineTicks.last;
            for (var r = 0; r < runeCount; r++) {
              if (cursorIndex < cursorTicks.length) {
                tick = cursorTicks[cursorIndex++];
              }
              if (tick < previousCursorTick) tick = previousCursorTick;
              previousCursorTick = tick;
            }
            if (grapheme == '/') continue;
            visibleCharacters.add(grapheme);
            lineTicks.add(tick);
          }
          if (visibleCharacters.isEmpty) continue;
          final lineIndex = _karaokeLines.length;
          _karaokeLines.add(_KaraokeLine(
            characters: visibleCharacters,
            ticks: lineTicks,
          ));
          for (var c = 0; c < lineTicks.length; c++) {
            _karaokePoints.add(_KaraokePoint(lineIndex, c, lineTicks[c]));
          }
        }

        if (_karaokePoints.isEmpty) {
          _karaokeSourceStatus = 'พบไฟล์ NCN แต่ไม่มีจุดเวลาเนื้อร้องที่อ่านได้';
        } else {
          _karaokeSourceStatus =
              'NCN: โหลดเนื้อร้อง ${_karaokeLines.length} บรรทัด (${_karaokePoints.length} จุด) แล้ว';
        }
      } catch (e) {
        _karaokeSourceStatus = 'อ่านไฟล์ NCN ไม่สำเร็จ: $e';
      }
    } else if (_embeddedMidiLyrics.isNotEmpty) {
      _karaokeSourceStatus = 'พบเนื้อร้องที่ฝังอยู่ใน MIDI/KAR';
    } else {
      final missing = <String>[];
      if (lyricFile == null) missing.add('Lyrics');
      if (cursorFile == null) missing.add('Cursor');
      _karaokeSourceStatus = missing.isEmpty
          ? 'ไม่พบข้อมูลเนื้อร้อง'
          : 'ไม่พบโฟลเดอร์ ${missing.join(' และ ')} ที่ตรงกับเพลงนี้';
    }
    if (mounted) setState(() {});
  }

  void _updateKaraokePosition(Duration position, MidiPlayer midiPlayer) {
    if (_karaokePoints.isNotEmpty) {
      // Convert elapsed playback time back to the MIDI's absolute tick using
      // its tempo map. Multiplying the entire elapsed time by currentBpm is
      // inaccurate for songs containing tempo changes.
      final tempoMap = midiPlayer.timeline?.tempoMap;
      final ppq = tempoMap?.ppq ?? 480;
      final midiTick = tempoMap?.durationToTick(position) ??
          (position.inMilliseconds *
                  (midiPlayer.currentBpm > 0 ? midiPlayer.currentBpm : 120.0) *
                  ppq /
                  60000)
              .round();
      final ncnTick = (midiTick * 24 / ppq).floor();
      var found = -1;
      for (var i = 0; i < _karaokePoints.length; i++) {
        if (_karaokePoints[i].tick <= ncnTick) {
          found = i;
        } else {
          break;
        }
      }
      if (found < 0) {
        if (_karaokeLineIndex != 0 || _karaokeCharacterIndex != -1) {
          _karaokeLineIndex = 0;
          _karaokeCharacterIndex = -1;
          if (mounted) setState(() {});
        }
        return;
      }
      final point = _karaokePoints[found];
      if (point.lineIndex != _karaokeLineIndex ||
          point.characterIndex != _karaokeCharacterIndex) {
        _karaokeLineIndex = point.lineIndex;
        _karaokeCharacterIndex = point.characterIndex;
        if (mounted) setState(() {});
      }
      return;
    }

    if (_embeddedMidiLyrics.isNotEmpty) {
      var found = -1;
      for (var i = 0; i < _embeddedMidiLyrics.length; i++) {
        if (_embeddedMidiLyrics[i].timestamp <= position) {
          found = i;
        } else {
          break;
        }
      }
      if (found != _embeddedLyricIndex) {
        _embeddedLyricIndex = found;
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _changeMidiKey(int semitones) async {
    final midi = _midiPlayer;
    if (midi == null) return;
    final next = (_midiKeyShift + semitones).clamp(-12, 12).toInt();
    midi.transpose = next;
    if (mounted) setState(() => _midiKeyShift = next);
  }

  String _normalizeKaraokeSearch(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[\s\-_.()\[\]{}]+'), '');

  bool _karaokeTextMatches(String text, String query) {
    final candidate = _normalizeKaraokeSearch(text);
    final needle = _normalizeKaraokeSearch(query);
    if (needle.isEmpty) return false;
    if (candidate.contains(needle)) return true;
    // Match abbreviated input too: all typed characters may be non-adjacent.
    var position = 0;
    for (final rune in needle.runes) {
      final found = candidate.indexOf(String.fromCharCode(rune), position);
      if (found < 0) return false;
      position = found + 1;
    }
    return true;
  }

  Future<Map<String, String>> _karaokeSearchEntry(String path) async {
    var title = path.split(Platform.pathSeparator).last;
    title = title.replaceFirst(RegExp(r'\.(mid|midi|kar)$', caseSensitive: false), '');
    var artist = '';
    try {
      final lyricFile = await _findNcnCompanion(path, 'Lyrics', 'lyr');
      if (lyricFile != null) {
        final lines = _decodeThaiLyrics(await lyricFile.readAsBytes())
            .replaceAll('\r', '').split('\n');
        if (lines.isNotEmpty && lines[0].trim().isNotEmpty) title = lines[0].trim();
        if (lines.length > 1) artist = lines[1].trim();
      }
    } catch (_) {
      // Fall back to the filename when a .LYR sidecar is unavailable.
    }
    return <String, String>{'path': path, 'title': title, 'artist': artist};
  }

  void _onKaraokeSearchChanged(String value) {
    _karaokeSearchDebounce?.cancel();
    final query = value.trim();
    if (query.isEmpty) {
      setState(() {
        _karaokeSearchResults = <Map<String, String>>[];
        _showKaraokeSearchResults = false;
        _karaokeSearchLoading = false;
      });
      return;
    }
    setState(() {
      _showKaraokeSearchResults = true;
      _karaokeSearchLoading = true;
    });
    _karaokeSearchDebounce = Timer(const Duration(milliseconds: 180), () async {
      final paths = _playlist.where(_isMidiFile).toList(growable: false);
      final entries = await Future.wait(paths.map(_karaokeSearchEntry));
      if (!mounted || _karaokeSearchController.text.trim() != query) return;
      final matches = entries.where((entry) =>
        _karaokeTextMatches(entry['title'] ?? '', query) ||
        _karaokeTextMatches(entry['artist'] ?? '', query) ||
        _karaokeTextMatches(entry['path'] ?? '', query)
      ).take(12).toList(growable: false);
      setState(() {
        _karaokeSearchResults = matches;
        _karaokeSearchLoading = false;
        _showKaraokeSearchResults = true;
      });
    });
  }

  Widget _buildKaraokeSongSearch() {
    if (!_playlist.any(_isMidiFile) || _showBrowser || _isVideo ||
        (_currentPath != null && !_isMidiFile(_currentPath!))) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _karaokeSearchController,
            onChanged: _onKaraokeSearchChanged,
            style: const TextStyle(color: Colors.white, fontSize: 16),
            decoration: InputDecoration(
              hintText: 'ค้นหาเพลง / นักร้อง (พิมพ์บางส่วนได้)',
              hintStyle: const TextStyle(color: Colors.white54),
              prefixIcon: const Icon(Icons.search, color: Color(0xFF16B8A6)),
              suffixIcon: _karaokeSearchController.text.isEmpty ? null : IconButton(
                tooltip: 'ล้างคำค้นหา',
                onPressed: () {
                  _karaokeSearchController.clear();
                  _onKaraokeSearchChanged('');
                },
                icon: const Icon(Icons.close, color: Colors.white70),
              ),
              filled: true,
              fillColor: const Color(0xFF172235),
              contentPadding: const EdgeInsets.symmetric(vertical: 13, horizontal: 14),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
            ),
          ),
          if (_showKaraokeSearchResults)
            Container(
              margin: const EdgeInsets.only(top: 5),
              constraints: const BoxConstraints(maxHeight: 245),
              decoration: BoxDecoration(
                color: const Color(0xFF101A2A),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF16B8A6).withOpacity(.45)),
                boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 12, offset: Offset(0, 5))],
              ),
              child: _karaokeSearchLoading
                  ? const Padding(
                      padding: EdgeInsets.all(16),
                      child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  : _karaokeSearchResults.isEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(15),
                          child: Text('ไม่พบเพลงในรายการคาราโอเกะที่เพิ่มไว้', style: TextStyle(color: Colors.white60)),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          itemCount: _karaokeSearchResults.length,
                          separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white10),
                          itemBuilder: (context, index) {
                            final entry = _karaokeSearchResults[index];
                            return ListTile(
                              dense: true,
                              leading: const Icon(Icons.music_note, color: Color(0xFF16B8A6)),
                              title: Text(entry['title'] ?? '', maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                              subtitle: Text(
                                (entry['artist'] ?? '').isEmpty ? 'ไม่ระบุศิลปิน' : entry['artist']!,
                                maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white54),
                              ),
                              trailing: const Icon(Icons.play_circle_fill, color: Color(0xFF16B8A6)),
                              onTap: () async {
                                final path = entry['path'];
                                final selectedIndex = path == null ? -1 : _playlist.indexOf(path);
                                setState(() {
                                  _showKaraokeSearchResults = false;
                                  _karaokeSearchController.clear();
                                });
                                if (selectedIndex >= 0) await _playIndex(selectedIndex);
                              },
                            );
                          },
                        ),
            ),
        ],
      ),
    );
  }

  Widget _buildKaraokeDisplay() {
    final hasNcn = _karaokeLines.isNotEmpty;
    final title = _karaokeSongTitle.isNotEmpty ? _karaokeSongTitle : _title;
    final artist = _karaokeArtist;
    if (hasNcn) {
      final line = _karaokeLines[_karaokeLineIndex.clamp(0, _karaokeLines.length - 1).toInt()];
      final nextLineIndex = (_karaokeLineIndex + 1).clamp(0, _karaokeLines.length - 1).toInt();
      final nextLine = _karaokeLines[nextLineIndex];
      final active = _karaokeCharacterIndex.clamp(-1, line.characters.length - 1).toInt();
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
        color: const Color(0xff080d18),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(title, style: const TextStyle(color: Colors.white70, fontSize: 17), maxLines: 1, overflow: TextOverflow.ellipsis),
            if (artist.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(artist, style: const TextStyle(color: Colors.white38, fontSize: 13), maxLines: 1, overflow: TextOverflow.ellipsis),
            ],
            const Spacer(),
            Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: RichText(
                  textAlign: TextAlign.center,
                  text: TextSpan(children: [
                    for (var i = 0; i < line.characters.length; i++)
                      TextSpan(
                        text: line.characters[i],
                        style: TextStyle(
                          color: i < active ? const Color(0xff20d6b2) : (i == active ? const Color(0xffffdf65) : Colors.white),
                          fontSize: 40,
                          fontWeight: FontWeight.w800,
                          shadows: i == active ? const [Shadow(color: Color(0x99ffdf65), blurRadius: 14)] : null,
                        ),
                      ),
                  ]),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(nextLineIndex == _karaokeLineIndex ? '' : nextLine.text,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54, fontSize: 25, fontWeight: FontWeight.w600)),
            const Spacer(),
            Text(_karaokeSourceStatus, style: const TextStyle(color: Colors.white30, fontSize: 11)),
          ],
        ),
      );
    }

    if (_embeddedMidiLyrics.isNotEmpty) {
      final current = _embeddedLyricIndex >= 0 && _embeddedLyricIndex < _embeddedMidiLyrics.length
          ? _embeddedMidiLyrics[_embeddedLyricIndex].text : 'กำลังรอเนื้อร้อง';
      final next = _embeddedLyricIndex + 1 < _embeddedMidiLyrics.length
          ? _embeddedMidiLyrics[_embeddedLyricIndex + 1].text : '';
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(24),
        color: const Color(0xff080d18),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text(title, style: const TextStyle(color: Colors.white70, fontSize: 17)),
          if (artist.isNotEmpty) Text(artist, style: const TextStyle(color: Colors.white38, fontSize: 13)),
          const Spacer(),
          Text(current, textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xffffdf65), fontSize: 38, fontWeight: FontWeight.w800)),
          const SizedBox(height: 20),
          Text(next, textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white54, fontSize: 24, fontWeight: FontWeight.w600)),
          const Spacer(),
          Text(_karaokeSourceStatus, style: const TextStyle(color: Colors.white30, fontSize: 11)),
        ]),
      );
    }

    return Container(
      width: double.infinity,
      color: const Color(0xff080d18),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        const Icon(Icons.lyrics_outlined, size: 64, color: Color(0xff16b8a6)),
        const SizedBox(height: 14),
        Text(title, style: const TextStyle(fontSize: 20, color: Colors.white70)),
        const SizedBox(height: 8),
        Text(_karaokeSourceStatus, style: const TextStyle(color: Colors.white54)),
      ]),
    );
  }

  bool _isMidiFile(String path) {
    final ext = path.split('.').last.toLowerCase();
    return const {'mid', 'midi', 'kar'}.contains(ext);
  }

  Future<void> _stopMidiPlayback() async {
    await _midiPositionSubscription?.cancel();
    _midiPositionSubscription = null;
    await _midiEventSubscription?.cancel();
    _midiEventSubscription = null;
    _clearMidiMixerActivity();
    final midi = _midiPlayer;
    _midiPlayer = null;
    _midiPlaying = false;
    _midiCompletionHandled = false;
    _karaokeLines.clear();
    _karaokePoints.clear();
    _embeddedMidiLyrics = <MidiLyricSpan>[];
    _karaokeLineIndex = 0;
    _karaokeCharacterIndex = -1;
    _embeddedLyricIndex = -1;
    _karaokeSourceStatus = 'รอเพลงคาราโอเกะ';
    if (midi != null) {
      try {
        await midi.stop();
      } catch (_) {}
      try {
        await midi.dispose();
      } catch (_) {}
    }
  }

  Future<void> _ensureSoLoudInitialized() async {
    if (!SoLoud.instance.isInitialized) {
      await SoLoud.instance.init(
        renderAheadFrames: 1024,
        devicePeriodFrames: 128,
      );
      SoLoud.instance.setMaxActiveVoiceCount(256);
    }
  }

  String _soundFontDisplayName(String path) {
    return path.split(Platform.pathSeparator).last;
  }

  Future<void> _restoreSavedSoundFont() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedPaths = prefs.getStringList('karaoke_soundfont_paths') ??
          <String>[];
      final legacyPath =
          prefs.getString('karaoke_soundfont_path')?.trim() ?? '';

      _savedSoundFontPaths
        ..clear()
        ..addAll(savedPaths.where((path) => path.trim().isNotEmpty));

      // Migrate the previous single-SoundFont setting into the saved list.
      if (legacyPath.isNotEmpty &&
          !_savedSoundFontPaths.contains(legacyPath)) {
        _savedSoundFontPaths.insert(0, legacyPath);
        await prefs.setStringList(
          'karaoke_soundfont_paths',
          _savedSoundFontPaths,
        );
      }

      final selectedPath = legacyPath.isNotEmpty
          ? legacyPath
          : (_savedSoundFontPaths.isNotEmpty
              ? _savedSoundFontPaths.first
              : '');
      if (selectedPath.isEmpty || !await File(selectedPath).exists()) {
        if (mounted) setState(() {});
        return;
      }

      await _loadSoundFontPath(selectedPath, showMessage: false);
    } catch (e) {
      debugPrint('Could not restore saved SoundFont: $e');
      if (mounted) {
        _message('โหลด SoundFont ที่บันทึกไว้ไม่สำเร็จ: $e');
      }
    }
  }

  Future<void> _saveSoundFontList({String? selectedPath}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      'karaoke_soundfont_paths',
      _savedSoundFontPaths,
    );
    if (selectedPath == null || selectedPath.isEmpty) {
      await prefs.remove('karaoke_soundfont_path');
    } else {
      await prefs.setString('karaoke_soundfont_path', selectedPath);
    }
  }

  Future<void> _loadSoundFontPath(
    String path, {
    bool showMessage = true,
  }) async {
    if (!await File(path).exists()) {
      _message('ไม่พบไฟล์ SoundFont: $path');
      return;
    }

    if (mounted) setState(() => _busy = true);
    try {
      await _stopMidiPlayback();
      await _player.pause();
      await _ensureSoLoudInitialized();

      final loadedFont = await SoundFontFile.fromFile(path);
      final newPlayer = loadedFont.createPlayer();
      final oldPlayer = _soundFontPlayer;

      _soundFontFile = loadedFont;
      _soundFontPlayer = newPlayer;
      _soundFontPath = path;

      if (!_savedSoundFontPaths.contains(path)) {
        _savedSoundFontPaths.add(path);
      }
      await _saveSoundFontList(selectedPath: path);

      if (oldPlayer != null) await oldPlayer.dispose();

      if (mounted) {
        setState(() {});
        if (showMessage) {
          _message('เลือก SoundFont แล้ว: ${_soundFontDisplayName(path)}');
        }
      }
    } catch (e) {
      if (showMessage) _message('โหลด SoundFont ไม่สำเร็จ: $e');
      rethrow;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseSoundFont() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowMultiple: false,
      allowedExtensions: const ['sf2', 'sf3', 'sfz', 'zip'],
    );
    if (result == null || result.files.single.path == null) return;

    try {
      await _loadSoundFontPath(result.files.single.path!);
    } catch (_) {
      // _loadSoundFontPath already reports the loading error.
    }
  }

  Future<void> _removeSavedSoundFont(String path) async {
    _savedSoundFontPaths.remove(path);
    final isSelected = _soundFontPath == path;

    if (isSelected) {
      await _stopMidiPlayback();
      final oldPlayer = _soundFontPlayer;
      _soundFontPlayer = null;
      _soundFontFile = null;
      _soundFontPath = null;
      if (oldPlayer != null) await oldPlayer.dispose();
    }

    await _saveSoundFontList(
      selectedPath: isSelected ? null : _soundFontPath,
    );
    if (mounted) {
      setState(() {});
      _message(
        isSelected
            ? 'ลบ SoundFont ออกจากรายการแล้ว กรุณาเลือกไฟล์ก่อนเล่น MIDI'
            : 'ลบ SoundFont ออกจากรายการแล้ว',
      );
    }
  }

  Future<void> _togglePlayback() async {
    final midi = _midiPlayer;
    if (midi != null) {
      try {
        if (_midiPlaying) {
          await midi.pause();
          if (mounted) setState(() => _midiPlaying = false);
        } else {
          await midi.play();
          if (mounted) setState(() => _midiPlaying = true);
        }
      } catch (e) {
        _message('ควบคุม MIDI ไม่สำเร็จ: $e');
      }
      return;
    }
    await _player.playOrPause();
  }

  Future<void> _stopCurrentPlayback() async {
    final midi = _midiPlayer;
    if (midi != null) {
      await midi.stop();
      if (mounted) setState(() => _midiPlaying = false);
      return;
    }
    await _player.stop();
  }

  String _drumGroupForNote(int note) {
    if (note == 35 || note == 36) return 'kick';
    if (note == 38 || note == 40) return 'snare';
    if (note == 39) return 'clap';
    if (note == 42 || note == 44 || note == 46) return 'hihat';
    if (const <int>{41, 43, 45, 47, 48, 50}.contains(note)) return 'tom';
    if (const <int>{49, 51, 52, 55, 57, 59}.contains(note)) return 'cymbal';
    return 'other';
  }

  MidiFile _applyMidiDrumMix(MidiFile source) {
    final adjustedTracks = source.tracks.map((track) {
      final adjustedEvents = track.events.map<MidiEvent>((event) {
        // GM percussion is channel index 9 (MIDI Channel 10).
        // Velocity-zero NoteOn events are NoteOff messages and must remain zero.
        if (event is NoteOnEvent &&
            event.channel == 9 &&
            event.velocity > 0) {
          final group = _drumGroupForNote(event.note);
          // Give the drum mixer an additional 50% of attenuation headroom.
          // A slider value of 100 now outputs at 50% of the original velocity.
          const drumOutputScale = 0.5;
          final gain =
              (_midiDrumLevels[group] ?? 100.0) / 100.0 * drumOutputScale;
          final velocity = (event.velocity * gain).round().clamp(1, 127).toInt();
          return NoteOnEvent(
            channel: event.channel,
            note: event.note,
            velocity: velocity,
            deltaTime: event.deltaTime,
            absoluteTick: event.absoluteTick,
          );
        }
        return event;
      }).toList(growable: false);
      return MidiTrack(
        trackNumber: track.trackNumber,
        name: track.name,
        events: adjustedEvents,
      );
    }).toList(growable: false);

    return MidiFile(header: source.header, tracks: adjustedTracks);
  }

  Future<void> _restartMidiWithDrumMix() async {
    final path = _currentPath;
    if (path == null || !_isMidiFile(path)) return;
    await _playMidiFile(path);
  }

  Future<void> _playMidiFile(String path) async {
    // Keep the saved SoundFont restore and NCN karaoke features, but preserve
    // the original Phase 1 MIDI playback sequence that produced correct sound.
    await _soundFontRestoreTask;
    var fontPlayer = _soundFontPlayer;
    if (fontPlayer == null) {
      _message('เลือก SoundFont สำหรับเล่น MIDI ก่อนครับ');
      await _chooseSoundFont();
      fontPlayer = _soundFontPlayer;
      if (fontPlayer == null) return;
    }

    await _player.stop();
    await _stopMidiPlayback();

    final parsedMidiFile = await MidiReader.fromFile(File(path));
    final midiFile = _applyMidiDrumMix(parsedMidiFile);
    final midiPlayer = MidiPlayer(player: fontPlayer);
    await midiPlayer.load(midiFile, autoPreload: true);
    midiPlayer.speedMultiplier = _playbackRate;
    // Start all MIDI channel buses muted, then fade them up to the saved
    // master/mixer levels. This prevents the first notes of a new song from
    // briefly playing at the SoundFont engine's previous/default loud level.
    for (var i = 0; i < 16; i++) {
      midiPlayer.setChannelVolume(i, 0.0);
      midiPlayer.setChannelMute(i, _midiMixerMuted[i]);
    }

    _midiPlayer = midiPlayer;
    _midiCompletionHandled = false;
    _midiKeyShift = 0;
    await _loadKaraokeSidecars(path, midiPlayer);
    _midiEventSubscription = midiPlayer.eventStream.listen(
      _handleMidiPlaybackEvent,
    );
    _midiPositionSubscription = midiPlayer.positionStream.listen((position) {
      if (!mounted) return;
      _updateKaraokePosition(position, midiPlayer);
      if (!_midiCompletionHandled &&
          midiPlayer.duration > Duration.zero &&
          position >= midiPlayer.duration) {
        _midiCompletionHandled = true;
        _midiPlaying = false;
        if (mounted) setState(() {});
        Future<void>.microtask(() => _playNext(automatic: true));
      }
    });

    await midiPlayer.play();

    // Fade in over ~280 ms to the current master and per-channel mixer
    // settings. Reapply the target gain after playback starts because MIDI
    // files may contain initial channel-volume controller events.
    const fadeSteps = 8;
    for (var step = 1; step <= fadeSteps; step++) {
      if (!mounted || !identical(_midiPlayer, midiPlayer)) return;
      final fade = step / fadeSteps;
      for (var i = 0; i < 16; i++) {
        midiPlayer.setChannelVolume(
          i,
          (_volume / 100.0) *
              (_midiMixerLevels[i] / 100.0) *
              fade,
        );
        midiPlayer.setChannelMute(i, _midiMixerMuted[i]);
      }
      if (step < fadeSteps) {
        await Future<void>.delayed(const Duration(milliseconds: 35));
      }
    }

    if (!mounted) return;
    setState(() {
      _midiPlaying = true;
      _currentPath = path;
      _title = path.split(Platform.pathSeparator).last;
      _isVideo = false;
      _fullscreen = false;
    });
  }

  Future<void> _chooseFiles() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      // Show every file in the selected folder. Some Windows file-picker
      // filters hide karaoke sidecars such as uppercase .LYR and .CUR.
      // We filter playable files in Dart below, so sidecars stay visible
      // without ever becoming separate playlist entries.
      type: FileType.any,
    );
    if (result == null) return;

    // .LYR and .CUR are companion data files, not playable playlist items.
    // They remain beside the MIDI file and _loadKaraokeSidecars discovers
    // them automatically by matching the MIDI filename stem.
    const playableExtensions = {
      'mp3', 'wav', 'flac', 'm4a', 'aac', 'ogg',
      'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi',
      'mid', 'midi', 'kar',
    };
    final paths = result.files
        .map((file) => file.path)
        .whereType<String>()
        .where((path) => path.isNotEmpty)
        .where((path) => playableExtensions.contains(
              path.split('.').last.toLowerCase(),
            ))
        .toList();

    if (paths.isEmpty) {
      _message('ไม่พบไฟล์เพลงที่รองรับ กรุณาเลือกไฟล์ MP3, MP4 หรือ MIDI (.MID/.KAR)');
      return;
    }

    final firstNewIndex = _playlist.length;
    setState(() {
      _playlist.addAll(paths);
      _savedPlaylists[_activePlaylistName] = List<String>.from(_playlist);
    });
    await _savePlaylists();

    if (_currentPath == null) {
      await _playIndex(firstNewIndex);
    } else {
      _message('เพิ่ม ${paths.length} ไฟล์ลงใน Playlist แล้ว');
    }
  }

  Future<void> _playIndex(int index) async {
    if (index < 0 || index >= _playlist.length) return;
    _currentIndex = index;
    await _openFile(_playlist[index]);
  }

  Future<void> _openFile(String path) async {
    setState(() => _busy = true);
    try {
      if (_isMidiFile(path)) {
        await _playMidiFile(path);
        return;
      }

      // Keep the MIDI synthesizer separate from media_kit. Switching back to
      // MP3/MP4 closes the MIDI sequencer before the original playback path.
      await _stopMidiPlayback();
      final ext = path.split('.').last.toLowerCase();
      final video = {'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi'}.contains(ext);
      await _player.stop();
      final platform = _player.platform;
      if (platform is NativePlayer) {
        // Apply only the existing Equalizer filter chain.
        try {
          await platform.setProperty('af', _buildAudioFilterString());
        } catch (filterError) {
          _message('ตั้งค่า EQ ไม่สำเร็จ จะเปิดไฟล์โดยไม่ใช้ EQ');
          try {
            await platform.setProperty('af', '');
          } catch (_) {}
        }
      } else if (_eqEnabled) {
        _message('อุปกรณ์เล่นนี้ไม่รองรับตัวกรองเสียง จะเล่นเพลงตามปกติ');
      }
      await _player.open(Media(path), play: false);
      await _player.setRate(_playbackRate);
      await _player.play();
      if (!mounted) return;
      setState(() {
        _currentPath = path;
        _title = path.split(Platform.pathSeparator).last;
        _isVideo = video;
        _fullscreen = false;
      });
    } catch (e) {
      _message('เปิดไฟล์ไม่สำเร็จ: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playNext({bool automatic = false}) async {
    if (_playlist.isEmpty) return;

    if (automatic && _repeatMode == 1) {
      final midi = _midiPlayer;
      if (midi != null) {
        await midi.seek(Duration.zero);
        await midi.play();
        if (mounted) setState(() => _midiPlaying = true);
      } else {
        await _player.seek(Duration.zero);
        await _player.play();
      }
      _midiCompletionHandled = false;
      return;
    }

    if (_shuffleEnabled && _playlist.length > 1) {
      final choices = List<int>.generate(_playlist.length, (i) => i)
        ..remove(_currentIndex);
      await _playIndex(choices[Random().nextInt(choices.length)]);
      return;
    }

    final next = _currentIndex + 1;
    if (next < _playlist.length) {
      await _playIndex(next);
    } else if (_repeatMode == 2) {
      await _playIndex(0);
    } else if (!automatic) {
      _message('ถึงไฟล์สุดท้ายของ Playlist แล้ว');
    }
  }

  Future<void> _playPrevious() async {
    if (_playlist.isEmpty) return;
    if (_shuffleEnabled && _playlist.length > 1) {
      final choices = List<int>.generate(_playlist.length, (i) => i)
        ..remove(_currentIndex);
      await _playIndex(choices[Random().nextInt(choices.length)]);
    } else if (_currentIndex > 0) {
      await _playIndex(_currentIndex - 1);
    } else {
      final midi = _midiPlayer;
      if (midi != null) {
        await midi.seek(Duration.zero);
        await midi.play();
        if (mounted) setState(() => _midiPlaying = true);
      } else {
        await _player.seek(Duration.zero);
        await _player.play();
      }
    }
  }

  Future<void> _setPlaybackRate(double rate) async {
    try {
      final midi = _midiPlayer;
      if (midi != null) {
        midi.speedMultiplier = rate;
      } else {
        await _player.setRate(rate);
      }
      if (mounted) setState(() => _playbackRate = rate);
    } catch (e) {
      _message('ปรับความเร็วการเล่นไม่สำเร็จ: $e');
    }
  }

  Future<void> _removeFromPlaylist(int index) async {
    final wasCurrent = index == _currentIndex;
    setState(() {
      _playlist.removeAt(index);
      if (index < _currentIndex) {
        _currentIndex--;
      } else if (wasCurrent) {
        _currentIndex = -1;
      }
      _savedPlaylists[_activePlaylistName] = List<String>.from(_playlist);
    });
    await _savePlaylists();

    if (wasCurrent) {
      if (_playlist.isNotEmpty) {
        final nextIndex = index.clamp(0, _playlist.length - 1).toInt();
        await _playIndex(nextIndex);
      } else {
        await _stopCurrentPlayback();
        if (mounted) {
          setState(() {
            _currentPath = null;
            _title = 'ยังไม่ได้เลือกไฟล์';
            _isVideo = false;
            _fullscreen = false;
          });
        }
      }
    }
  }

  void _clearPlaylist() async {
    setState(() {
      _playlist.clear();
      _currentIndex = -1;
      _currentPath = null;
      _title = 'ยังไม่ได้เลือกไฟล์';
      _isVideo = false;
      _fullscreen = false;
      _savedPlaylists[_activePlaylistName] = <String>[];
    });
    await _savePlaylists();
    await _stopCurrentPlayback();
  }


  void _selectEqPreset(String name, void Function(void Function()) setDialogState) {
    final values = _eqPresets[name];
    if (values == null) return;
    setDialogState(() {
      _selectedPreset = name;
      for (var i = 0; i < _eqGains.length; i++) {
        _eqGains[i] = values[i];
      }
      _eqEnabled = true;
    });
    _applyEqualizer();
  }

  Future<void> _applyEqualizer() async {
    await _applyAudioFilters();
  }

  // Build the mpv filter chain for the Equalizer only.
  String _buildAudioFilterString() {
    final filters = <String>[];
    if (_eqEnabled) {
      for (var i = 0; i < _eqFrequencies.length; i++) {
        final gain = _eqGains[i].clamp(-12.0, 12.0);
        if (gain.abs() < 0.05) continue;
        filters.add(
          'equalizer=f=${_eqFrequencies[i]}:width_type=o:width=1:g=${gain.toStringAsFixed(1)}',
        );
      }
    }
    return filters.join(',');
  }

  // Apply the Equalizer filter chain while preserving playback position.
  Future<bool> _applyAudioFilters() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) {
      _message('ไม่สามารถปรับ Audio Filter บนระบบเล่นเสียงนี้ได้');
      return false;
    }

    // mpv may briefly stop/reconfigure its audio output when the filter chain
    // changes. Preserve the current playback state and position, then resume.
    final wasPlaying = _player.state.playing;
    final previousPosition = _player.state.position;

    try {
      await platform.setProperty('af', _buildAudioFilterString());

      if (wasPlaying) {
        await _player.seek(previousPosition);
        await _player.play();
      }
      return true;
    } catch (e) {
      // Do not leave a track paused if the filter change fails.
      if (wasPlaying) {
        try {
          await _player.seek(previousPosition);
          await _player.play();
        } catch (_) {
          // Preserve the original filter error for the user.
        }
      }
      _message('ตั้งค่า Audio Filter ไม่สำเร็จ: $e');
      return false;
    }
  }

  void _applyMidiMixerChannel(int index) {
    final midi = _midiPlayer;
    if (midi == null || index < 0 || index >= 16) return;

    // Use MidiPlayer's live per-channel bus controls.
    midi.setChannelVolume(
      index,
      _volume / 100.0 * (_midiMixerLevels[index] / 100.0),
    );
    midi.setChannelMute(index, _midiMixerMuted[index]);
  }

  void _setMidiMixerLevel(int index, double value, StateSetter refreshDialog) {
    if (index < 0 || index >= 16) return;
    setState(() => _midiMixerLevels[index] = value.clamp(0.0, 100.0).toDouble());
    refreshDialog(() {});
    _applyMidiMixerChannel(index);
  }

  void _toggleMidiMixerMute(int index, StateSetter refreshDialog) {
    if (index < 0 || index >= 16) return;
    setState(() => _midiMixerMuted[index] = !_midiMixerMuted[index]);
    refreshDialog(() {});
    _applyMidiMixerChannel(index);
  }

  void _resetMidiMixer(StateSetter refreshDialog) {
    setState(() {
      for (var i = 0; i < 16; i++) {
        _midiMixerLevels[i] = 100.0;
        _midiMixerMuted[i] = false;
      }
      _midiDrumLevels
        ..['kick'] = 50.0
        ..['snare'] = 45.0
        ..['clap'] = 40.0
        ..['hihat'] = 35.0
        ..['tom'] = 45.0
        ..['cymbal'] = 35.0
        ..['other'] = 40.0;
    });
    refreshDialog(() {});
    for (var i = 0; i < 16; i++) {
      _applyMidiMixerChannel(i);
    }
  }

  Future<void> _showMidiMixer() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          _midiMixerDialogRefresh = setDialogState;
          return AlertDialog(
        backgroundColor: const Color(0xFF18212C),
        title: Row(
          children: [
            const Expanded(child: Text('MIDI MIXER · 16 CHANNELS')),
            TextButton(
              onPressed: () => _resetMidiMixer(setDialogState),
              child: const Text('รีเซ็ต'),
            ),
          ],
        ),
        content: SizedBox(
          width: 520,
          height: 560,
          child: _midiPlayer == null
              ? const Center(child: Text('กรุณาเปิดเพลง MIDI/KAR ก่อน'))
              : ListView.separated(
                  itemCount: _midiDrumGroupOrder.length + 16,
                  separatorBuilder: (_, __) =>
                      const Divider(height: 1, color: Colors.white12),
                  itemBuilder: (context, itemIndex) {
                    if (itemIndex < _midiDrumGroupOrder.length) {
                      final group = _midiDrumGroupOrder[itemIndex];
                      final level = _midiDrumLevels[group] ?? 0.0;
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 125,
                              child: Text(
                                _midiDrumGroupLabels[group] ?? group,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Color(0xFFFFC857),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _buildMidiActivityLed(
                                    _isMidiIndicatorActive(
                                      _midiDrumIndicatorKey(group),
                                    ),
                                  ),
                                  Slider(
                                    min: 0,
                                    max: 100,
                                    divisions: 100,
                                    value: level,
                                    onChanged: (value) {
                                      setState(() => _midiDrumLevels[group] = value);
                                      setDialogState(() {});
                                    },
                                  ),
                                ],
                              ),
                            ),
                            SizedBox(
                              width: 38,
                              child: Text(
                                '${level.round()}%',
                                textAlign: TextAlign.end,
                                style: const TextStyle(fontSize: 10),
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    final index = itemIndex - _midiDrumGroupOrder.length;
                    final isDrum = index == 9;
                    final available = index < _midiPlayer!.channels.length;
                    final muted = _midiMixerMuted[index];
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 105,
                            child: Text(
                              isDrum
                                  ? 'CH 10 · DRUMS'
                                  : 'CH ${(index + 1).toString().padLeft(2, '0')}',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: isDrum
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                                color: isDrum
                                    ? const Color(0xFFFFC857)
                                    : Colors.white70,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: muted ? 'เปิดเสียงช่องนี้' : 'ปิดเสียงช่องนี้',
                            visualDensity: VisualDensity.compact,
                            onPressed: available
                                ? () => _toggleMidiMixerMute(index, setDialogState)
                                : null,
                            icon: Icon(
                              muted ? Icons.volume_off : Icons.volume_up,
                              size: 19,
                              color: muted
                                  ? Colors.redAccent
                                  : const Color(0xFF16B8A6),
                            ),
                          ),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _buildMidiActivityLed(
                                  _isMidiIndicatorActive(
                                    _midiChannelIndicatorKey(index),
                                  ),
                                ),
                                Slider(
                                  min: 0,
                                  max: 100,
                                  divisions: 100,
                                  value: _midiMixerLevels[index],
                                  onChanged: available
                                      ? (value) => _setMidiMixerLevel(index, value, setDialogState)
                                      : null,
                                ),
                              ],
                            ),
                          ),
                          SizedBox(
                            width: 38,
                            child: Text(
                              muted ? 'MUTE' : '${_midiMixerLevels[index].round()}%',
                              textAlign: TextAlign.end,
                              style: const TextStyle(fontSize: 10),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('ปิด'),
          ),
          FilledButton(
            onPressed: _currentPath != null && _isMidiFile(_currentPath!)
                ? () async {
                    Navigator.pop(dialogContext);
                    await _restartMidiWithDrumMix();
                  }
                : null,
            child: const Text('เริ่มเพลงใหม่เพื่อใช้ค่ากลอง'),
          ),
        ],
      );
        },
      ),
    );
    _midiMixerDialogRefresh = null;
  }

  Widget _buildMidiActivityLed(bool active) {
    return SizedBox(
      height: 13,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 90),
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: active ? const Color(0xFF39F56A) : Colors.white24,
              boxShadow: active
                  ? const [
                      BoxShadow(
                        color: Color(0xAA39F56A),
                        blurRadius: 7,
                        spreadRadius: 1,
                      ),
                    ]
                  : const [],
            ),
          ),
          const SizedBox(width: 5),
          Text(
            active ? 'กำลังเล่น' : ' ',
            style: TextStyle(
              fontSize: 9,
              height: 1,
              color: active ? const Color(0xFF39F56A) : Colors.white24,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showEqualizer() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xFF18212C),
          title: const Text('EQUALIZER · 10 BAND'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('เปิด Equalizer'),
                    value: _eqEnabled,
                    onChanged: (value) {
                      setDialogState(() => _eqEnabled = value);
                      _applyEqualizer();
                    },
                  ),
                  const Divider(color: Colors.white24),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text('SOUND PRESETS', style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1.0)),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final name in ['Natural Hi-Fi', 'Studio Vocal', 'Audiophile', 'Flat'])
                        ChoiceChip(
                          label: Text(name),
                          selected: _selectedPreset == name,
                          onSelected: (_) => _selectEqPreset(name, setDialogState),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'ปรับโทนเสียงแบบนุ่มนวล • ค่าเริ่มต้นเน้นความเป็นธรรมชาติ',
                    style: TextStyle(fontSize: 11, color: Colors.white60),
                  ),
                  const Divider(color: Colors.white24),
                  for (var i = 0; i < _eqFrequencies.length; i++)
                    Row(
                      children: [
                        SizedBox(
                          width: 54,
                          child: Text(
                            _eqFrequencies[i] >= 1000
                                ? '${_eqFrequencies[i] ~/ 1000}k'
                                : '${_eqFrequencies[i]}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            min: -12,
                            max: 12,
                            divisions: 48,
                            value: _eqGains[i],
                            onChanged: !_eqEnabled
                                ? null
                                : (value) {
                                    // Update the slider smoothly; apply the
                                    // audio filter once the user releases it.
                                    setDialogState(() {
                                      _eqGains[i] = value;
                                      _selectedPreset = 'Custom';
                                    });
                                  },
                            onChangeEnd: !_eqEnabled
                                ? null
                                : (_) => _applyEqualizer(),
                          ),
                        ),
                        SizedBox(
                          width: 48,
                          child: Text(
                            '${_eqGains[i] >= 0 ? '+' : ''}${_eqGains[i].toStringAsFixed(1)}',
                            textAlign: TextAlign.end,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                setDialogState(() {
                  for (var i = 0; i < _eqGains.length; i++) {
                    _eqGains[i] = 0;
                  }
                  _selectedPreset = 'Flat';
                  _eqEnabled = true;
                });
                _applyEqualizer();
              },
              child: const Text('RESET'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('เสร็จสิ้น'),
            ),
          ],
        ),
      ),
    );
  }

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void dispose() {
    _completedSubscription?.cancel();
    _midiPositionSubscription?.cancel();
    _midiEventSubscription?.cancel();
    for (final timer in _midiActivityTimers.values) {
      timer.cancel();
    }
    _midiActivityTimers.clear();
    final midi = _midiPlayer;
    _midiPlayer = null;
    final soundFontPlayer = _soundFontPlayer;
    _soundFontPlayer = null;
    if (midi != null || soundFontPlayer != null) {
      unawaited(() async {
        if (midi != null) await midi.dispose();
        if (soundFontPlayer != null) await soundFontPlayer.dispose();
      }());
    }
    _webMessageSubscription?.cancel();
    _browserAddressController.dispose();
    _karaokeSearchDebounce?.cancel();
    _karaokeSearchController.dispose();
    _youtubeSuggestionDebounce?.cancel();
    _youtubeSearchController.dispose();
    _youtubeDirectController.dispose();
    unawaited(_webviewController.dispose());
    final server = _youtubePlayerServer;
    if (server != null) unawaited(server.close(force: true));
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xFF10151D),
        appBar: (_fullscreen || _youtubeFullscreen)
            ? null
            : AppBar(
                title: const Text('WiangKaew Media Player'),
                actions: [
                  TextButton.icon(
                    onPressed: _busy || !_playlistsLoaded ? null : _chooseFiles,
                    icon: const Icon(Icons.playlist_add),
                    label: const Text('เพิ่มหลายไฟล์'),
                  ),
                  PopupMenuButton<String>(
                    enabled: !_busy,
                    tooltip: 'จัดการ SoundFont',
                    onSelected: (value) async {
                      if (value == '__add_soundfont__') {
                        await _chooseSoundFont();
                      } else if (value.startsWith('__select__:')) {
                        await _loadSoundFontPath(
                          value.substring('__select__:'.length),
                        );
                      } else if (value.startsWith('__delete__:')) {
                        await _removeSavedSoundFont(
                          value.substring('__delete__:'.length),
                        );
                      }
                    },
                    itemBuilder: (context) => <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(
                        value: '__add_soundfont__',
                        child: const Row(
                          children: [
                            Icon(Icons.add, size: 18),
                            SizedBox(width: 8),
                            Text('เพิ่ม SoundFont จากไฟล์'),
                          ],
                        ),
                      ),
                      const PopupMenuDivider(),
                      if (_savedSoundFontPaths.isEmpty)
                        const PopupMenuItem<String>(
                          enabled: false,
                          child: Text('ยังไม่มี SoundFont ที่บันทึกไว้'),
                        ),
                      ..._savedSoundFontPaths.expand(
                        (path) => <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(
                            value: '__select__:$path',
                            child: Row(
                              children: [
                                Icon(
                                  _soundFontPath == path
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_unchecked,
                                  size: 18,
                                  color: _soundFontPath == path
                                      ? Theme.of(context).colorScheme.primary
                                      : null,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _soundFontDisplayName(path),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (_soundFontPath == path)
                                  const Text(' ใช้อยู่'),
                              ],
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: '__delete__:$path',
                            child: Padding(
                              padding: const EdgeInsets.only(left: 28),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.delete_outline,
                                    size: 17,
                                    color: Colors.redAccent,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    'ลบออกจากรายการ',
                                    style: TextStyle(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .error,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.piano),
                        const SizedBox(width: 5),
                        Text(
                          _soundFontPlayer == null
                              ? 'SoundFont'
                              : _soundFontDisplayName(_soundFontPath ?? ''),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      if (!_showBrowser) {
                        await _pauseLocalPlaybackForYouTube();
                        setState(() {
                          _showBrowser = true;
                          _youtubeMode = 0;
                          _youtubeShowingPlayer = false;
                          _youtubeCurrentVideoId = null;
                          _youtubeCurrentTitle = null;
                        });
                        await _openYouTube();
                      } else {
                        setState(() => _showBrowser = false);
                      }
                    },
                    icon: Icon(
                      _showBrowser ? Icons.library_music : Icons.smart_display,
                    ),
                    label: Text(_showBrowser ? 'กลับ PLAYER' : 'YOUTUBE'),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
        body: _youtubeFullscreen
            ? Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    color: Colors.black,
                    child: _webviewInitialized
                        ? Webview(_webviewController)
                        : const Center(child: CircularProgressIndicator()),
                  ),
                  Positioned(
                    top: 12,
                    right: 12,
                    child: IconButton.filled(
                      tooltip: 'ออกจากเต็มหน้าจอ YouTube',
                      onPressed: () => setState(() => _youtubeFullscreen = false),
                      icon: const Icon(Icons.fullscreen_exit),
                    ),
                  ),
                ],
              )
            : _fullscreen
                ? Stack(
                    fit: StackFit.expand,
                    children: [
                      Container(
                        color: Colors.black,
                        child: Video(
                          controller: _videoController,
                          fit: BoxFit.contain,
                        ),
                      ),
                      Positioned(
                        top: 12,
                        right: 12,
                        child: IconButton.filled(
                          tooltip: 'ออกจากเต็มหน้าจอ',
                          onPressed: () => setState(() => _fullscreen = false),
                          icon: const Icon(Icons.fullscreen_exit),
                        ),
                      ),
                    ],
                  )
                : (_showBrowser && _youtubeMode == 0)
                    ? Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                            child: _buildYouTubeSearchBar(),
                          ),
                          Expanded(child: _buildBrowser()),
                        ],
                      )
                    : Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
                child: Column(
                  children: [
                    if (_showBrowser) _buildYouTubeSearchBar(),
                    if (!_showBrowser && !_isVideo) _buildKaraokeSongSearch(),
                    Expanded(
                      flex: 5,
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: Colors.black,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: Colors.white12),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: _showBrowser
                            ? (_youtubeMode == 1 && !_youtubeShowingPlayer
                                ? _buildYouTubeResults()
                                : Stack(
                                    children: [
                                      Positioned.fill(
                                        child: !_webviewInitialized
                                            ? const Center(child: CircularProgressIndicator())
                                            : Webview(_webviewController),
                                      ),
                                      // Keep the app-level fullscreen control available
                                      // for both normal YouTube browsing and API playback.
                                      Positioned(
                                        top: 8,
                                        right: 8,
                                        child: IconButton.filled(
                                          tooltip: 'ขยาย YouTube เต็มหน้าจอ',
                                          onPressed: () => setState(() => _youtubeFullscreen = true),
                                          icon: const Icon(Icons.fullscreen),
                                        ),
                                      ),
                                    ],
                                  ))
                            : _isVideo && _currentPath != null
                            ? Video(
                                controller: _videoController,
                                fit: BoxFit.contain,
                              )
                            : _midiPlayer != null
                                ? _buildKaraokeDisplay()
                                : Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          _currentPath == null
                                              ? Icons.library_music
                                              : Icons.graphic_eq,
                                          size: 78,
                                          color: const Color(0xFF16B8A6),
                                        ),
                                        const SizedBox(height: 14),
                                        Text(
                                          _currentPath == null
                                              ? 'เลือกไฟล์ MP3 หรือ MP4 เพื่อเริ่มเล่น'
                                              : 'กำลังเล่นเสียง',
                                          style: const TextStyle(fontSize: 18),
                                        ),
                                      ],
                                    ),
                                  ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const Icon(Icons.music_video, color: Color(0xFF16B8A6)),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _showBrowser
                                ? (_youtubeCurrentVideoId == null
                                    ? (_youtubeMode == 0
                                        ? 'YouTube · Browser ปกติ'
                                        : 'YouTube · เลือกวิดีโอจากผลการค้นหา')
                                    : 'YouTube · ${_youtubeCurrentTitle ?? _youtubeCurrentVideoId} · $_youtubePlaybackStatus')
                                : _title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 16),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Equalizer 10 Band',
                          onPressed: _showEqualizer,
                          icon: const Icon(Icons.equalizer, color: Color(0xFF16B8A6)),
                        ),
                        IconButton(
                          tooltip: 'MIDI Mixer แยกเสียงเครื่องดนตรี',
                          onPressed: _midiPlayer == null ? null : _showMidiMixer,
                          icon: const Icon(Icons.tune, color: Color(0xFFFFC857)),
                        ),
                        if (_busy)
                          const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                      ],
                    ),
                    if (_midiPlayer != null)
                      StreamBuilder<Duration>(
                        stream: _midiPlayer!.positionStream,
                        initialData: _midiPlayer!.position,
                        builder: (context, ps) {
                          final pos = ps.data ?? Duration.zero;
                          final dur = _midiPlayer?.duration ?? Duration.zero;
                          final max = dur.inMilliseconds > 0
                              ? dur.inMilliseconds.toDouble()
                              : 1.0;
                          final value = pos.inMilliseconds
                              .toDouble()
                              .clamp(0.0, max);
                          return Column(
                            children: [
                              Slider(
                                value: value,
                                max: max,
                                onChanged: dur == Duration.zero
                                    ? null
                                    : (v) => _midiPlayer?.seek(
                                          Duration(milliseconds: v.round()),
                                        ),
                              ),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [_format(pos), _format(dur)]
                                    .map((s) => Text(s))
                                    .toList(),
                              ),
                            ],
                          );
                        },
                      )
                    else
                      StreamBuilder<Duration>(
                        stream: _player.stream.position,
                        builder: (context, ps) {
                          final pos = ps.data ?? Duration.zero;
                          return StreamBuilder<Duration>(
                            stream: _player.stream.duration,
                            builder: (context, ds) {
                              final dur = ds.data ?? Duration.zero;
                              final max = dur.inMilliseconds > 0
                                  ? dur.inMilliseconds.toDouble()
                                  : 1.0;
                              final value = pos.inMilliseconds
                                  .toDouble()
                                  .clamp(0.0, max);
                              return Column(
                                children: [
                                  Slider(
                                    value: value,
                                    max: max,
                                    onChanged: dur == Duration.zero
                                        ? null
                                        : (v) => _player.seek(
                                              Duration(milliseconds: v.round()),
                                            ),
                                  ),
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [_format(pos), _format(dur)]
                                        .map((s) => Text(s))
                                        .toList(),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          _volume <= 0
                              ? Icons.volume_off
                              : _volume < 50
                                  ? Icons.volume_down
                                  : Icons.volume_up,
                          color: const Color(0xFF16B8A6),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Slider(
                            min: 0,
                            max: 100,
                            divisions: 100,
                            value: _volume,
                            onChanged: _setPlayerVolume,
                          ),
                        ),
                        SizedBox(
                          width: 42,
                          child: Text(
                            '${_volume.round()}%',
                            textAlign: TextAlign.end,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: 'ก่อนหน้า',
                          onPressed: _currentIndex >= 0 && _playlist.length > 1 ? _playPrevious : null,
                          icon: const Icon(Icons.skip_previous),
                        ),
                        IconButton.filledTonal(
                          tooltip: 'เล่น / หยุดชั่วคราว',
                          iconSize: 34,
                          onPressed: _currentPath == null || _showBrowser
                              ? null
                              : _togglePlayback,
                          icon: _midiPlayer != null
                              ? Icon(_midiPlaying ? Icons.pause : Icons.play_arrow)
                              : StreamBuilder<bool>(
                                  stream: _player.stream.playing,
                                  builder: (context, s) => Icon(
                                    s.data == true ? Icons.pause : Icons.play_arrow,
                                  ),
                                ),
                        ),
                        IconButton(
                          tooltip: 'ถัดไป',
                          onPressed: _currentIndex >= 0 &&
                                  (_playlist.length > 1 || _repeatMode == 2)
                              ? _playNext
                              : null,
                          icon: const Icon(Icons.skip_next),
                        ),
                        IconButton(
                          tooltip: 'หยุด',
                          onPressed: _currentPath == null || _showBrowser ? null : _stopCurrentPlayback,
                          icon: const Icon(Icons.stop),
                        ),
                        IconButton(
                          tooltip: 'เต็มหน้าจอวิดีโอ',
                          onPressed: !_isVideo || _currentPath == null
                              ? null
                              : () => setState(() => _fullscreen = true),
                          icon: const Icon(Icons.fullscreen),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 0,
                      children: [
                        Tooltip(
                          message: _repeatMode == 0
                              ? 'เล่นซ้ำ: ปิด'
                              : _repeatMode == 1
                                  ? 'เล่นซ้ำเพลงนี้'
                                  : 'เล่นซ้ำ Playlist',
                          child: IconButton(
                            onPressed: () => setState(
                              () => _repeatMode = (_repeatMode + 1) % 3,
                            ),
                            color: _repeatMode == 0
                                ? Colors.white70
                                : const Color(0xFF16B8A6),
                            icon: Icon(
                              _repeatMode == 1 ? Icons.repeat_one : Icons.repeat,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'สุ่มเพลง',
                          child: IconButton(
                            onPressed: () => setState(
                              () => _shuffleEnabled = !_shuffleEnabled,
                            ),
                            color: _shuffleEnabled
                                ? const Color(0xFF16B8A6)
                                : Colors.white70,
                            icon: const Icon(Icons.shuffle),
                          ),
                        ),
                        if (_midiPlayer != null) ...[
                          IconButton(
                            tooltip: 'ลดคีย์ 1 ครึ่งเสียง',
                            onPressed: _midiKeyShift <= -12 ? null : () => _changeMidiKey(-1),
                            icon: const Icon(Icons.remove_circle_outline),
                          ),
                          Text('KEY ${_midiKeyShift > 0 ? '+' : ''}$_midiKeyShift',
                              style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xff16b8a6))),
                          IconButton(
                            tooltip: 'เพิ่มคีย์ 1 ครึ่งเสียง',
                            onPressed: _midiKeyShift >= 12 ? null : () => _changeMidiKey(1),
                            icon: const Icon(Icons.add_circle_outline),
                          ),
                        ],
                        PopupMenuButton<double>(
                          tooltip: _midiPlayer != null ? 'ปรับ Tempo MIDI' : 'ความเร็วการเล่น',
                          initialValue: _playbackRate,
                          onSelected: _setPlaybackRate,
                          itemBuilder: (context) => [0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.5, 1.75, 2.0]
                              .map((rate) => PopupMenuItem<double>(
                                    value: rate,
                                    child: Text(rate == 1.0
                                        ? '1.0×  ปกติ'
                                        : '${rate.toStringAsFixed(2).replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '')}×'),
                                  ))
                              .toList(),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.speed, size: 18),
                                const SizedBox(width: 6),
                                Text('${_playbackRate.toStringAsFixed(2).replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '')}×'),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      flex: 3,
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: const Color(0xFF18212C),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.white10),
                        ),
                        child: Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 8, 8, 6),
                              child: Row(
                                children: [
                                  const Icon(Icons.queue_music,
                                      color: Color(0xFF16B8A6)),
                                  const SizedBox(width: 8),
                                  PopupMenuButton<String>(
                                    tooltip: 'เลือก Playlist',
                                    onSelected: _switchPlaylist,
                                    itemBuilder: (context) => _savedPlaylists.keys
                                        .map((name) => PopupMenuItem<String>(
                                              value: name,
                                              child: Row(
                                                children: [
                                                  if (name == _activePlaylistName)
                                                    const Icon(Icons.check, size: 18, color: Color(0xFF16B8A6)),
                                                  if (name == _activePlaylistName)
                                                    const SizedBox(width: 8),
                                                  Text('$name (${(_savedPlaylists[name] ?? const <String>[]).length})'),
                                                ],
                                              ),
                                            ))
                                        .toList(),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          _activePlaylistName,
                                          style: const TextStyle(fontWeight: FontWeight.bold),
                                        ),
                                        const Icon(Icons.arrow_drop_down),
                                      ],
                                    ),
                                  ),
                                  const Spacer(),
                                  Text('${_playlist.length} ไฟล์',
                                      style: const TextStyle(color: Colors.white60)),
                                  IconButton(
                                    tooltip: 'สร้าง Playlist ใหม่',
                                    onPressed: !_playlistsLoaded ? null : _createPlaylist,
                                    icon: const Icon(Icons.playlist_add),
                                  ),
                                  IconButton(
                                    tooltip: 'ล้าง Playlist',
                                    onPressed:
                                        _playlist.isEmpty ? null : _clearPlaylist,
                                    icon: const Icon(Icons.delete_sweep_outlined),
                                  ),
                                  IconButton(
                                    tooltip: 'เพิ่มไฟล์',
                                    onPressed: _busy || !_playlistsLoaded ? null : _chooseFiles,
                                    icon: const Icon(Icons.add),
                                  ),
                                ],
                              ),
                            ),
                            const Divider(height: 1, color: Colors.white12),
                            Expanded(
                              child: _playlist.isEmpty
                                  ? const Center(
                                      child: Text(
                                        'ยังไม่มีไฟล์ใน Playlist — กด + เพื่อเพิ่ม MP3 / MP4 / MIDI / KAR',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: Colors.white54),
                                      ),
                                    )
                                  : ListView.builder(
                                      itemCount: _playlist.length,
                                      itemBuilder: (context, index) {
                                        final path = _playlist[index];
                                        final name = path
                                            .split(Platform.pathSeparator)
                                            .last;
                                        final selected = index == _currentIndex;
                                        return ListTile(
                                          dense: true,
                                          selected: selected,
                                          selectedTileColor:
                                              const Color(0x3316B8A6),
                                          leading: Icon(
                                            selected
                                                ? Icons.volume_up
                                                : Icons.play_arrow,
                                            color: selected
                                                ? const Color(0xFF16B8A6)
                                                : Colors.white70,
                                          ),
                                          title: Text(
                                            name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          subtitle: Text(
                                            path,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                fontSize: 10,
                                                color: Colors.white38),
                                          ),
                                          onTap: () => _playIndex(index),
                                          trailing: IconButton(
                                            tooltip: 'นำออกจาก Playlist',
                                            icon: const Icon(Icons.close, size: 18),
                                            onPressed: () =>
                                                _removeFromPlaylist(index),
                                          ),
                                        );
                                      },
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
      );

  String _format(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }
}
