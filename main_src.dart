import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const QuarterTonePianoApp());
}

class QuarterTonePianoApp extends StatelessWidget {
  const QuarterTonePianoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Quarter Piano',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0B1220),
      ),
      home: const DualManualPianoPage(),
    );
  }
}

class DualManualPianoPage extends StatefulWidget {
  const DualManualPianoPage({super.key});

  @override
  State<DualManualPianoPage> createState() => _DualManualPianoPageState();
}

class _DualManualPianoPageState extends State<DualManualPianoPage> {
  static const int _octavesPerManual = 2;
  static const int _topStartMidi = 48; // C3 -> B4 (use 36 for C2 -> B3)
  static const int _bottomStartMidi = 72; // C5 -> B6 (use 60 for C4 -> B5)

  static const int _sampleRate = 44100;
  static const double _duration = 1.1;
  static const int _expectedWavBytes = 44 + 48510 * 2; // 44100 * 1.1 = 48510

  static const int _poolSize = 8;
  static const List<String> _noteNames = [
    'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B',
  ];

  final List<AudioPlayer> _players = [];
  int _nextPlayer = 0;
  PlayerMode _playerMode = PlayerMode.mediaPlayer;
  Future<void>? _initFuture;
  bool _switchingMode = false;

  final Map<String, Future<String>> _wavFutures = {};
  Directory? _tempDir;
  String? _lastError;

  // Global quarter-tone toggles (0..11) + per-key overrides (MIDI XOR)
  final Set<int> _quarterClasses = {};
  final Set<int> _toggledMidis = {};
  bool _singleKeyEditMode = false;

  // Reference count per MIDI note (safe even if ranges overlap)
  final Map<int, int> _activeCounts = {};

  @override
  void initState() {
    super.initState();
    _initFuture = _initAudio();
  }

  Future<void> _initAudio() async {
    try {
      await AudioPlayer.global.setAudioContext(
        AudioContext(
          android: AudioContextAndroid(
            isSpeakerphoneOn: false,
            stayAwake: false,
            contentType: AndroidContentType.music,
            usageType: AndroidUsageType.media,
            audioFocus: AndroidAudioFocus.none,
          ),
        ),
      );
    } catch (_) {
      // Proceed with default platform AudioContext if custom context fails.
    }

    await _rebuildPlayers();
    _prewarmNormalNotes();
  }

  Future<void> _rebuildPlayers() async {
    final oldPlayers = List<AudioPlayer>.from(_players);
    _players.clear();
    _nextPlayer = 0;

    for (final p in oldPlayers) {
      try {
        await p.dispose();
      } catch (_) {}
    }

    final created = <AudioPlayer>[];
    for (int i = 0; i < _poolSize; i++) {
      try {
        final player = AudioPlayer();
        await player.setPlayerMode(_playerMode);
        await player.setReleaseMode(ReleaseMode.stop);
        await player.setVolume(1.0);
        created.add(player);
      } catch (e) {
        if (created.isEmpty) {
          _reportError('Audio init: $e');
          break;
        }
      }
    }

    if (!mounted) {
      for (final p in created) {
        try {
          await p.dispose();
        } catch (_) {}
      }
      return;
    }

    _players.addAll(created);
  }

  void _reportError(String message) {
    if (!mounted) return;
    setState(() {
      _lastError = message;
    });
  }

  Iterable<int> _visibleMidis() {
    final midis = <int>{};
    const count = _octavesPerManual * 12;
    for (int i = 0; i < count; i++) {
      midis.add(_topStartMidi + i);
      midis.add(_bottomStartMidi + i);
    }
    return midis;
  }

  Future<void> _prewarmNormalNotes() async {
    for (final midi in _visibleMidis()) {
      if (!mounted) return;
      try {
        await _ensureWavFile(midi, false);
      } catch (_) {
        // Disk cache optional; BytesSource fallback handles playback.
        return;
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  void _prewarmQuarterClass(int pitchClass) {
    for (final midi in _visibleMidis()) {
      if (midi % 12 == pitchClass) {
        _ensureWavFile(midi, true).catchError((_) => '');
      }
    }
  }

  Uint8List _wavBytesFor(int midi, bool quarterDown) {
    final shiftedMidi = midi - (quarterDown ? 0.5 : 0.0);
    final freq = 440.0 * math.pow(2.0, (shiftedMidi - 69.0) / 12.0).toDouble();
    return _generatePianoWavBytes(
      freq,
      sampleRate: _sampleRate,
      duration: _duration,
    );
  }

  Future<String> _ensureWavFile(int midi, bool quarterDown) {
    final key = '${midi}_${quarterDown ? 1 : 0}';
    return _wavFutures.putIfAbsent(key, () async {
      try {
        final dir = _tempDir ??= await getTemporaryDirectory();
        final file = File('${dir.path}/qtp2_$key.wav');
        final valid =
            (await file.exists()) && (await file.length()) == _expectedWavBytes;
        if (!valid) {
          final bytes = _wavBytesFor(midi, quarterDown);
          await file.writeAsBytes(bytes, flush: true);
        }
        return file.path;
      } catch (e) {
        _wavFutures.remove(key);
        rethrow;
      }
    });
  }

  bool _isQuarterTone(int midi) {
    return _quarterClasses.contains(midi % 12) != _toggledMidis.contains(midi);
  }

  Future<void> _playMidi(int midi) async {
    if (_players.isEmpty) {
      await (_initFuture ??= _initAudio());
      if (_players.isEmpty || !mounted) return;
    }

    final player = _players[_nextPlayer];
    _nextPlayer = (_nextPlayer + 1) % _players.length;

    final quarterDown = _isQuarterTone(midi);
    Source source;
    try {
      final path = await _ensureWavFile(midi, quarterDown);
      source = DeviceFileSource(path);
    } catch (_) {
      source = BytesSource(_wavBytesFor(midi, quarterDown));
    }

    if (!mounted) return;

    try {
      if (player.state == PlayerState.playing ||
          player.state == PlayerState.paused) {
        try {
          await player.stop();
        } catch (_) {}
      }
      await player.play(source, volume: 1.0);
    } catch (e) {
      if (_playerMode == PlayerMode.mediaPlayer && source is DeviceFileSource) {
        try {
          await player.play(
            BytesSource(_wavBytesFor(midi, quarterDown)),
            volume: 1.0,
          );
          return;
        } catch (e2) {
          _reportError('Play failed: $e2');
          return;
        }
      }
      _reportError('Play failed: $e');
    }
  }

  Future<void> _togglePlayerMode() async {
    if (_switchingMode) return;
    _switchingMode = true;
    final nextMode = _playerMode == PlayerMode.mediaPlayer
        ? PlayerMode.lowLatency
        : PlayerMode.mediaPlayer;
    setState(() {
      _playerMode = nextMode;
      _lastError = null;
    });
    await _rebuildPlayers();
    _switchingMode = false;
  }

  void _handleNoteDown(int midi) {
    if (_singleKeyEditMode) {
      setState(() {
        if (!_toggledMidis.remove(midi)) {
          _toggledMidis.add(midi);
        }
      });
      _playMidi(midi);
      return;
    }

    setState(() {
      _activeCounts[midi] = (_activeCounts[midi] ?? 0) + 1;
    });
    _playMidi(midi);
  }

  void _handleNoteUp(int midi) {
    if (_singleKeyEditMode) return;
    setState(() {
      final next = (_activeCounts[midi] ?? 0) - 1;
      if (next <= 0) {
        _activeCounts.remove(midi);
      } else {
        _activeCounts[midi] = next;
      }
    });
  }

  void _toggleQuarterClass(int pitchClass) {
    setState(() {
      if (!_quarterClasses.remove(pitchClass)) {
        _quarterClasses.add(pitchClass);
        _prewarmQuarterClass(pitchClass);
      }
    });
  }

  void _resetTuning() {
    setState(() {
      _quarterClasses.clear();
      _toggledMidis.clear();
    });
  }

  @override
  void dispose() {
    for (final player in _players) {
      try {
        player.dispose();
      } catch (_) {}
    }
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeMidis = _activeCounts.keys.toSet();
    final hasAnyTuning = _quarterClasses.isNotEmpty || _toggledMidis.isNotEmpty;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildTopBar(hasAnyTuning),
            if (_lastError != null)
              Container(
                width: double.infinity,
                color: const Color(0xFF7F1D1D),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _lastError!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => setState(() => _lastError = null),
                      child: const Icon(
                        Icons.close,
                        color: Colors.white,
                        size: 16,
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _PianoManual(
                startMidi: _topStartMidi,
                octaves: _octavesPerManual,
                activeMidis: activeMidis,
                allowSlide: !_singleKeyEditMode,
                isQuarterTone: _isQuarterTone,
                onNoteDown: _handleNoteDown,
                onNoteUp: _handleNoteUp,
              ),
            ),
            Container(
              height: 6,
              color: const Color(0xFF1E3A5F),
              alignment: Alignment.center,
              child: Container(
                height: 2,
                color: const Color(0xFF0EA5E9),
              ),
            ),
            Expanded(
              child: _PianoManual(
                startMidi: _bottomStartMidi,
                octaves: _octavesPerManual,
                activeMidis: activeMidis,
                allowSlide: !_singleKeyEditMode,
                isQuarterTone: _isQuarterTone,
                onNoteDown: _handleNoteDown,
                onNoteUp: _handleNoteUp,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(bool hasAnyTuning) {
    final isMedia = _playerMode == PlayerMode.mediaPlayer;

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: const BoxDecoration(
        color: Color(0xFF0F1B2E),
        border: Border(bottom: BorderSide(color: Color(0xFF1E3A5F), width: 1)),
      ),
      child: Row(
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '¼♭',
              style: TextStyle(
                color: Color(0xFF38BDF8),
                fontWeight: FontWeight.bold,
                fontSize: 15,
              ),
            ),
          ),
          Expanded(
            child: Row(
              children: List.generate(12, (pc) {
                final active = _quarterClasses.contains(pc);
                final isSharp = _noteNames[pc].contains('#');
                return Expanded(
                  child: GestureDetector(
                    onTap: () => _toggleQuarterClass(pc),
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 2),
                      decoration: BoxDecoration(
                        color: active
                            ? const Color(0xFF0284C7)
                            : (isSharp
                                ? const Color(0xFF1E293B)
                                : const Color(0xFF334155)),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: active
                              ? const Color(0xFF7DD3FC)
                              : const Color(0xFF475569),
                          width: 1,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        active ? '${_noteNames[pc]}½' : _noteNames[pc],
                        style: TextStyle(
                          color: active ? Colors.white : const Color(0xFFE2E8F0),
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
          const SizedBox(width: 6),
          GestureDetector(
            onTap: _togglePlayerMode,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: isMedia
                      ? const Color(0xFF475569)
                      : const Color(0xFF38BDF8),
                ),
              ),
              alignment: Alignment.center,
              child: Text(
                isMedia ? 'MP' : 'LL',
                style: TextStyle(
                  color: isMedia
                      ? const Color(0xFFCBD5E1)
                      : const Color(0xFF7DD3FC),
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          GestureDetector(
            onTap: () {
              setState(() {
                _singleKeyEditMode = !_singleKeyEditMode;
                _activeCounts.clear();
              });
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: _singleKeyEditMode
                    ? const Color(0xFF0284C7)
                    : const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: _singleKeyEditMode
                      ? const Color(0xFF7DD3FC)
                      : const Color(0xFF475569),
                ),
              ),
              alignment: Alignment.center,
              child: const Text(
                'مفرد',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: hasAnyTuning ? _resetTuning : null,
            tooltip: 'إعادة الضبط',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            icon: Icon(
              Icons.restart_alt,
              size: 20,
              color: hasAnyTuning
                  ? const Color(0xFF38BDF8)
                  : const Color(0xFF475569),
            ),
          ),
        ],
      ),
    );
  }
}

class _PianoManual extends StatefulWidget {
  const _PianoManual({
    required this.startMidi,
    required this.octaves,
    required this.activeMidis,
    required this.allowSlide,
    required this.isQuarterTone,
    required this.onNoteDown,
    required this.onNoteUp,
  });

  final int startMidi;
  final int octaves;
  final Set<int> activeMidis;
  final bool allowSlide;
  final bool Function(int midi) isQuarterTone;
  final ValueChanged<int> onNoteDown;
  final ValueChanged<int> onNoteUp;

  @override
  State<_PianoManual> createState() => _PianoManualState();
}

class _PianoManualState extends State<_PianoManual> {
  static const List<int> _whiteSemitones = [0, 2, 4, 5, 7, 9, 11];
  static const Map<int, int> _blackBoundary = {
    1: 1, // C#
    3: 2, // D#
    6: 4, // F#
    8: 5, // G#
    10: 6, // A#
  };

  final Map<int, int> _pointerToMidi = {};

  int? _hitTestMidi(Offset pos, double maxW, double maxH) {
    if (pos.dx < 0 || pos.dx >= maxW || pos.dy < 0 || pos.dy >= maxH) {
      return null;
    }

    final whiteCount = widget.octaves * 7;
    final whiteW = maxW / whiteCount;
    final blackW = whiteW * 0.58;
    final blackH = maxH * 0.58;

    if (pos.dy <= blackH) {
      for (int oct = 0; oct < widget.octaves; oct++) {
        for (final entry in _blackBoundary.entries) {
          final centerX = (oct * 7 + entry.value) * whiteW;
          if (pos.dx >= centerX - blackW / 2 &&
              pos.dx <= centerX + blackW / 2) {
            return widget.startMidi + oct * 12 + entry.key;
          }
        }
      }
    }

    final whiteIndex = (pos.dx / whiteW).floor().clamp(0, whiteCount - 1);
    final oct = whiteIndex ~/ 7;
    final degree = whiteIndex % 7;
    return widget.startMidi + oct * 12 + _whiteSemitones[degree];
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final maxH = constraints.maxHeight;
        final whiteCount = widget.octaves * 7;
        final whiteW = maxW / whiteCount;
        final blackW = whiteW * 0.58;
        final blackH = maxH * 0.58;

        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            final midi = _hitTestMidi(e.localPosition, maxW, maxH);
            if (midi != null) {
              _pointerToMidi[e.pointer] = midi;
              widget.onNoteDown(midi);
            }
          },
          onPointerMove: (e) {
            if (!widget.allowSlide) return;
            final newMidi = _hitTestMidi(e.localPosition, maxW, maxH);
            final oldMidi = _pointerToMidi[e.pointer];
            if (newMidi != oldMidi) {
              if (oldMidi != null) widget.onNoteUp(oldMidi);
              if (newMidi != null) {
                _pointerToMidi[e.pointer] = newMidi;
                widget.onNoteDown(newMidi);
              } else {
                _pointerToMidi.remove(e.pointer);
              }
            }
          },
          onPointerUp: (e) {
            final oldMidi = _pointerToMidi.remove(e.pointer);
            if (oldMidi != null) widget.onNoteUp(oldMidi);
          },
          onPointerCancel: (e) {
            final oldMidi = _pointerToMidi.remove(e.pointer);
            if (oldMidi != null) widget.onNoteUp(oldMidi);
          },
          child: Stack(
            children: [
              // White keys
              Row(
                children: List.generate(whiteCount, (i) {
                  final oct = i ~/ 7;
                  final degree = i % 7;
                  final midi =
                      widget.startMidi + oct * 12 + _whiteSemitones[degree];
                  final isPressed = widget.activeMidis.contains(midi);
                  final isQuarter = widget.isQuarterTone(midi);
                  final isC = degree == 0;
                  final octaveNum = (midi ~/ 12) - 1;

                  return Expanded(
                    child: Container(
                      height: maxH,
                      decoration: BoxDecoration(
                        color:
                            isPressed ? const Color(0xFFBFDBFE) : Colors.white,
                        border: Border.all(
                          color: const Color(0xFF94A3B8),
                          width: 0.7,
                        ),
                      ),
                      padding: const EdgeInsets.only(bottom: 7),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (isQuarter)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 1,
                              ),
                              margin: const EdgeInsets.only(bottom: 4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0284C7),
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: const Text(
                                '¼♭',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          if (isC)
                            Text(
                              'C$octaveNum',
                              style: const TextStyle(
                                color: Color(0xFF334155),
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                }),
              ),
              // Black keys
              for (int oct = 0; oct < widget.octaves; oct++)
                for (final entry in _blackBoundary.entries)
                  Builder(
                    builder: (_) {
                      final midi = widget.startMidi + oct * 12 + entry.key;
                      final isPressed = widget.activeMidis.contains(midi);
                      final isQuarter = widget.isQuarterTone(midi);
                      final centerX = (oct * 7 + entry.value) * whiteW;

                      return Positioned(
                        left: centerX - blackW / 2,
                        top: 0,
                        width: blackW,
                        height: blackH,
                        child: Container(
                          decoration: BoxDecoration(
                            color: isPressed
                                ? const Color(0xFF1D4ED8)
                                : const Color(0xFF0F172A),
                            borderRadius: const BorderRadius.vertical(
                              bottom: Radius.circular(5),
                            ),
                            border: Border.all(
                              color: const Color(0xFF020617),
                              width: 1,
                            ),
                          ),
                          alignment: Alignment.bottomCenter,
                          padding: const EdgeInsets.only(bottom: 8),
                          child: isQuarter
                              ? Container(
                                  width: 10,
                                  height: 10,
                                  decoration: const BoxDecoration(
                                    color: Color(0xFF38BDF8),
                                    shape: BoxShape.circle,
                                  ),
                                )
                              : null,
                        ),
                      );
                    },
                  ),
            ],
          ),
        );
      },
    );
  }
}

/// Pure-Dart 16-bit mono PCM WAV synthesis (piano-like harmonics & smooth decay).
Uint8List _generatePianoWavBytes(
  double freq, {
  int sampleRate = 44100,
  double duration = 1.1,
}) {
  final numSamples = (sampleRate * duration).round();
  final dataSize = numSamples * 2;
  final byteData = ByteData(44 + dataSize);

  void writeAscii(int offset, String s) {
    for (int i = 0; i < s.length; i++) {
      byteData.setUint8(offset + i, s.codeUnitAt(i));
    }
  }

  writeAscii(0, 'RIFF');
  byteData.setUint32(4, 36 + dataSize, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  byteData.setUint32(16, 16, Endian.little);
  byteData.setUint16(20, 1, Endian.little); // PCM
  byteData.setUint16(22, 1, Endian.little); // Mono
  byteData.setUint32(24, sampleRate, Endian.little);
  byteData.setUint32(28, sampleRate * 2, Endian.little);
  byteData.setUint16(32, 2, Endian.little);
  byteData.setUint16(34, 16, Endian.little);
  writeAscii(36, 'data');
  byteData.setUint32(40, dataSize, Endian.little);

  final twoPiF = 2.0 * math.pi * freq;
  final decayRate = 2.5 + (freq / 700.0).clamp(0.0, 2.5);
  final attackSamples = sampleRate * 0.006;
  final tailSamples = sampleRate * 0.04;

  for (int i = 0; i < numSamples; i++) {
    final t = i / sampleRate;
    final attack = i < attackSamples ? (i / attackSamples) : 1.0;
    final tail =
        (numSamples - i) < tailSamples ? ((numSamples - i) / tailSamples) : 1.0;

    double sample = 0.65 * math.sin(twoPiF * t) * math.exp(-decayRate * t);
    if (freq * 2 < sampleRate * 0.45) {
      sample += 0.28 * math.sin(twoPiF * 2 * t) * math.exp(-decayRate * 1.5 * t);
    }
    if (freq * 3 < sampleRate * 0.45) {
      sample += 0.14 * math.sin(twoPiF * 3 * t) * math.exp(-decayRate * 2.2 * t);
    }
    if (freq * 4 < sampleRate * 0.45) {
      sample += 0.06 * math.sin(twoPiF * 4 * t) * math.exp(-decayRate * 2.6 * t);
    }

    final intSample =
        (sample * attack * tail * 27000).round().clamp(-32767, 32767);
    byteData.setInt16(44 + i * 2, intSample, Endian.little);
  }

  return byteData.buffer.asUint8List();
}
