 import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const WiangKaewMediaApp());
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

  String _title = 'ยังไม่ได้เลือกไฟล์';
  String? _currentPath;
  bool _isVideo = false;
  bool _busy = false;
  bool _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _player = Player();
    _videoController = VideoController(_player);
  }

  Future<void> _chooseFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: [
        'mp3', 'wav', 'flac', 'm4a', 'aac', 'ogg',
        'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi',
      ],
    );
    if (result == null || result.files.single.path == null) return;
    await _openFile(result.files.single.path!);
  }

  Future<void> _openFile(String path) async {
    setState(() => _busy = true);
    try {
      final ext = path.split('.').last.toLowerCase();
      final video = {'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi'}.contains(ext);
      await _player.open(Media(path), play: true);
      if (!mounted) return;
      setState(() {
        _currentPath = path;
        _title = path.split(Platform.pathSeparator).last;
        _isVideo = video;
        _fullscreen = false;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('เปิดไฟล์ไม่สำเร็จ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xFF10151D),
        appBar: _fullscreen
            ? null
            : AppBar(
                title: const Text('WiangKaew Media Player'),
                actions: [
                  IconButton(
                    tooltip: 'เลือกไฟล์ MP3 / MP4',
                    onPressed: _busy ? null : _chooseFile,
                    icon: const Icon(Icons.folder_open),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
        body: _fullscreen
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
            : Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    Expanded(
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: Colors.black,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: Colors.white12),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: _isVideo && _currentPath != null
                            ? Video(
                                controller: _videoController,
                                fit: BoxFit.contain,
                              )
                            : Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _currentPath == null
                                          ? Icons.library_music
                                          : Icons.graphic_eq,
                                      size: 88,
                                      color: const Color(0xFF16B8A6),
                                    ),
                                    const SizedBox(height: 16),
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
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        const Icon(Icons.music_video, color: Color(0xFF16B8A6)),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 16),
                          ),
                        ),
                        if (_busy)
                          const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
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
                                            Duration(
                                              milliseconds: v.round(),
                                            ),
                                          ),
                                ),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(_format(pos)),
                                    Text(_format(dur)),
                                  ],
                                ),
                              ],
                            );
                          },
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton.filledTonal(
                          tooltip: 'เล่น / หยุดชั่วคราว',
                          iconSize: 34,
                          onPressed: _currentPath == null
                              ? null
                              : _player.playOrPause,
                          icon: StreamBuilder<bool>(
                            stream: _player.stream.playing,
                            builder: (context, s) => Icon(
                              s.data == true ? Icons.pause : Icons.play_arrow,
                            ),
                          ),
                        ),
                        const SizedBox(width: 18),
                        IconButton(
                          tooltip: 'หยุด',
                          iconSize: 30,
                          onPressed: _currentPath == null ? null : _player.stop,
                          icon: const Icon(Icons.stop),
                        ),
                        const SizedBox(width: 18),
                        IconButton(
                          tooltip: 'เลือกไฟล์อื่น',
                          iconSize: 30,
                          onPressed: _chooseFile,
                          icon: const Icon(Icons.folder_open),
                        ),
                        const SizedBox(width: 18),
                        IconButton(
                          tooltip: 'เต็มหน้าจอวิดีโอ',
                          iconSize: 30,
                          onPressed: !_isVideo || _currentPath == null
                              ? null
                              : () => setState(() => _fullscreen = true),
                          icon: const Icon(Icons.fullscreen),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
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
