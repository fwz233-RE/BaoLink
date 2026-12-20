import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';


/// Binary framing protocol (`'BMIC'`) used over the full-duplex companion TCP
/// socket (`WeChatBoundsSync` on port 19877) when streaming real-time client
/// microphone audio into a controlled Windows PC's virtual USB microphone.
abstract final class CompanionMicProtocol {
  static const int magic0 = 0x42; // 'B'
  static const int magic1 = 0x4D; // 'M'
  static const int magic2 = 0x49; // 'I'
  static const int magic3 = 0x43; // 'C'

  static const int cmdStart = 1;
  static const int cmdPcm = 2;
  static const int cmdStop = 3;

  static Uint8List encodeStart({
    int sampleRate = 48000,
    int channels = 1,
  }) {
    final buf = Uint8List(9 + 6);
    final bd = ByteData.sublistView(buf);
    buf[0] = magic0;
    buf[1] = magic1;
    buf[2] = magic2;
    buf[3] = magic3;
    buf[4] = cmdStart;
    bd.setUint32(5, 6, Endian.little);
    bd.setUint32(9, sampleRate, Endian.little);
    bd.setUint16(13, channels, Endian.little);
    return buf;
  }

  static Uint8List encodePcm(Uint8List pcmBytes) {
    final buf = Uint8List(9 + pcmBytes.length);
    final bd = ByteData.sublistView(buf);
    buf[0] = magic0;
    buf[1] = magic1;
    buf[2] = magic2;
    buf[3] = magic3;
    buf[4] = cmdPcm;
    bd.setUint32(5, pcmBytes.length, Endian.little);
    buf.setRange(9, 9 + pcmBytes.length, pcmBytes);
    return buf;
  }

  static Uint8List encodeStop() {
    final buf = Uint8List(9);
    buf[0] = magic0;
    buf[1] = magic1;
    buf[2] = magic2;
    buf[3] = magic3;
    buf[4] = cmdStop;
    return buf;
  }
}

/// Captures 16-bit signed little-endian mono PCM (`s16le`) from the client's
/// default system microphone in ~20 ms chunks.
abstract class MicPcmCapturer {
  int get sampleRate;
  int get channels;
  Stream<Uint8List> get frames;

  Future<void> start();
  Future<void> stop();

  /// Normalized RMS audio level (`0.0 .. 1.0`) of a `s16le` PCM chunk.
  static double computeLevel(Uint8List pcm) {
    final sampleCount = pcm.length ~/ 2;
    if (sampleCount <= 0) return 0.0;
    final bd = ByteData.sublistView(pcm);
    var sumSq = 0.0;
    for (var i = 0; i < sampleCount; i++) {
      final s = bd.getInt16(i * 2, Endian.little) / 32768.0;
      sumSq += s * s;
    }
    final rms = math.sqrt(sumSq / sampleCount);
    return (rms * 3.2).clamp(0.0, 1.0);
  }
}

/// Cross-platform system microphone capturer:
/// - Linux: `parec` (PipeWire/PulseAudio) -> `pw-record` -> `arecord`
/// - Windows: native `winmm.dll` `waveInOpen` (`WAVE_MAPPER`)
/// - macOS: `ffmpeg` (`avfoundation`)
class SystemMicPcmCapturer extends MicPcmCapturer {
  SystemMicPcmCapturer({
    this.sampleRate = 48000,
    this.channels = 1,
  });

  @override
  final int sampleRate;

  @override
  final int channels;

  final StreamController<Uint8List> _controller =
      StreamController<Uint8List>.broadcast();

  Process? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  _WinMmWaveInCapturer? _winCapturer;
  bool _running = false;

  @override
  Stream<Uint8List> get frames => _controller.stream;

  int get _frameBytes => (sampleRate ~/ 50) * channels * 2; // 20 ms

  @override
  Future<void> start() async {
    if (_running) return;
    _running = true;
    try {
      if (Platform.isLinux) {
        await _startLinux();
        return;
      }
      if (Platform.isWindows) {
        final win = _WinMmWaveInCapturer(
          sampleRate: sampleRate,
          channels: channels,
          onFrame: (chunk) {
            if (_running && !_controller.isClosed) {
              _controller.add(chunk);
            }
          },
        );
        if (win.start()) {
          _winCapturer = win;
          return;
        }
      }
      if (Platform.isMacOS) {
        await _startProcess('ffmpeg', [
          '-loglevel',
          'quiet',
          '-f',
          'avfoundation',
          '-i',
          ':0',
          '-ac',
          '$channels',
          '-ar',
          '$sampleRate',
          '-f',
          's16le',
          '-',
        ]);
        return;
      }
      throw UnsupportedError('当前系统未找到可用的麦克风采集后端');
    } on Object {
      _running = false;
      rethrow;
    }
  }

  Future<String?> _pickLinuxMicSource() async {
    try {
      final defRes = await Process.run('pactl', ['get-default-source']);
      if (defRes.exitCode == 0) {
        final defName = (defRes.stdout as String).trim();
        if (defName.isNotEmpty &&
            !defName.endsWith('.monitor') &&
            !defName.contains('auto_null')) {
          return defName;
        }
      }
      final listRes = await Process.run('pactl', ['list', 'short', 'sources']);
      if (listRes.exitCode == 0) {
        for (final line in (listRes.stdout as String).split('\n')) {
          final cols = line.trim().split(RegExp(r'\s+'));
          if (cols.length >= 2) {
            final name = cols[1];
            if (!name.endsWith('.monitor') && !name.contains('auto_null')) {
              return name;
            }
          }
        }
      }
    } on Object {
      // Fall back to default parec source.
    }
    return null;
  }

  Future<void> _startLinux() async {
    final preferredSource = await _pickLinuxMicSource();
    final candidates = <(String, List<String>)>[
      if (preferredSource != null)
        (
          'parec',
          [
            '--device=$preferredSource',
            '--raw',
            '--format=s16le',
            '--rate=$sampleRate',
            '--channels=$channels',
            '--latency-msec=20',
          ],
        ),
      (
        'parec',
        [
          '--raw',
          '--format=s16le',
          '--rate=$sampleRate',
          '--channels=$channels',
          '--latency-msec=20',
        ],
      ),
      (
        'pw-record',
        [
          '--format=s16',
          '--rate=$sampleRate',
          '--channels=$channels',
          '--latency=20ms',
          '-',
        ],
      ),
      (
        'arecord',
        [
          '-q',
          '-f',
          'S16_LE',
          '-r',
          '$sampleRate',
          '-c',
          '$channels',
          '-t',
          'raw',
        ],
      ),
    ];

    Object? lastError;
    for (final (exe, args) in candidates) {
      try {
        await _startProcess(exe, args);
        return;
      } on Object catch (e) {
        lastError = e;
      }
    }
    throw StateError('无法启动 Linux 麦克风采集 ($lastError)');
  }

  Future<void> _startProcess(String executable, List<String> args) async {
    final proc = await Process.start(executable, args);
    var exitedEarly = false;
    var exitCodeValue = 0;
    unawaited(
      proc.exitCode.then((code) {
        exitedEarly = true;
        exitCodeValue = code;
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!_running) {
      proc.kill(ProcessSignal.sigterm);
      return;
    }
    if (exitedEarly && exitCodeValue != 0) {
      throw StateError('$executable exited with code $exitCodeValue');
    }

    _process = proc;
    final targetBytes = _frameBytes;
    final pending = BytesBuilder(copy: false);
    _stdoutSub = proc.stdout.listen(
      (chunk) {
        if (!_running || _controller.isClosed) return;
        pending.add(chunk);
        if (pending.length >= targetBytes) {
          final all = pending.takeBytes();
          var offset = 0;
          while (offset + targetBytes <= all.length) {
            _controller.add(
              Uint8List.fromList(all.sublist(offset, offset + targetBytes)),
            );
            offset += targetBytes;
          }
          if (offset < all.length) {
            pending.add(Uint8List.sublistView(all, offset));
          }
        }
      },
      onError: (Object _) {},
    );
    // Drain stderr silently so pipe buffers never stall.
    proc.stderr.listen((_) {}, onError: (Object _) {});
  }

  @override
  Future<void> stop() async {
    _running = false;
    _winCapturer?.stop();
    _winCapturer = null;
    await _stdoutSub?.cancel();
    _stdoutSub = null;
    final proc = _process;
    _process = null;
    if (proc != null) {
      proc.kill(ProcessSignal.sigterm);
    }
  }
}

// --- Windows WinMM FFI Microphone Capturer ----------------------------------

final class _WaveFormatEx extends ffi.Struct {
  @ffi.Uint16()
  external int wFormatTag;
  @ffi.Uint16()
  external int nChannels;
  @ffi.Uint32()
  external int nSamplesPerSec;
  @ffi.Uint32()
  external int nAvgBytesPerSec;
  @ffi.Uint16()
  external int nBlockAlign;
  @ffi.Uint16()
  external int wBitsPerSample;
  @ffi.Uint16()
  external int cbSize;
}

final class _WaveHdr extends ffi.Struct {
  external ffi.Pointer<ffi.Uint8> lpData;
  @ffi.Uint32()
  external int dwBufferLength;
  @ffi.Uint32()
  external int dwBytesRecorded;
  @ffi.IntPtr()
  external int dwUser;
  @ffi.Uint32()
  external int dwFlags;
  @ffi.Uint32()
  external int dwLoops;
  external ffi.Pointer<_WaveHdr> lpNext;
  @ffi.IntPtr()
  external int reserved;
}

typedef _WaveInOpenNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.IntPtr> phwi,
  ffi.Uint32 uDeviceID,
  ffi.Pointer<_WaveFormatEx> pwfx,
  ffi.IntPtr dwCallback,
  ffi.IntPtr dwInstance,
  ffi.Uint32 fdwOpen,
);
typedef _WaveInOpenDart = int Function(
  ffi.Pointer<ffi.IntPtr> phwi,
  int uDeviceID,
  ffi.Pointer<_WaveFormatEx> pwfx,
  int dwCallback,
  int dwInstance,
  int fdwOpen,
);

typedef _WaveInHdrNative = ffi.Uint32 Function(
  ffi.IntPtr hwi,
  ffi.Pointer<_WaveHdr> pwh,
  ffi.Uint32 cbwh,
);
typedef _WaveInHdrDart = int Function(
  int hwi,
  ffi.Pointer<_WaveHdr> pwh,
  int cbwh,
);

typedef _WaveInHandleNative = ffi.Uint32 Function(ffi.IntPtr hwi);
typedef _WaveInHandleDart = int Function(int hwi);

class _WinMmWaveInCapturer {
  _WinMmWaveInCapturer({
    required this.sampleRate,
    required this.channels,
    required this.onFrame,
  });

  final int sampleRate;
  final int channels;
  final void Function(Uint8List frame) onFrame;

  static const int _waveFormatPcm = 1;
  static const int _waveMapper = 0xFFFFFFFF;
  static const int _whdrDone = 0x00000001;
  static const int _numBuffers = 4;

  int _hWaveIn = 0;
  final List<ffi.Pointer<_WaveHdr>> _headers = [];
  final List<ffi.Pointer<ffi.Uint8>> _buffers = [];
  Timer? _pollTimer;
  late final _WaveInHdrDart _addBuffer;
  late final _WaveInHdrDart _unprepare;
  late final _WaveInHandleDart _reset;
  late final _WaveInHandleDart _close;

  bool start() {
    try {
      final winmm = ffi.DynamicLibrary.open('winmm.dll');
      final waveInOpen = winmm
          .lookupFunction<_WaveInOpenNative, _WaveInOpenDart>('waveInOpen');
      final prepare = winmm.lookupFunction<_WaveInHdrNative, _WaveInHdrDart>(
        'waveInPrepareHeader',
      );
      _addBuffer = winmm.lookupFunction<_WaveInHdrNative, _WaveInHdrDart>(
        'waveInAddBuffer',
      );
      _unprepare = winmm.lookupFunction<_WaveInHdrNative, _WaveInHdrDart>(
        'waveInUnprepareHeader',
      );
      final waveStart = winmm
          .lookupFunction<_WaveInHandleNative, _WaveInHandleDart>(
            'waveInStart',
          );
      _reset = winmm.lookupFunction<_WaveInHandleNative, _WaveInHandleDart>(
        'waveInReset',
      );
      _close = winmm.lookupFunction<_WaveInHandleNative, _WaveInHandleDart>(
        'waveInClose',
      );

      final phwi = _WinHeap.allocBytes<ffi.IntPtr>(ffi.sizeOf<ffi.IntPtr>());
      final wfx = _WinHeap.allocBytes<_WaveFormatEx>(ffi.sizeOf<_WaveFormatEx>());
      try {
        final blockAlign = channels * 2;
        wfx.ref
          ..wFormatTag = _waveFormatPcm
          ..nChannels = channels
          ..nSamplesPerSec = sampleRate
          ..nAvgBytesPerSec = sampleRate * blockAlign
          ..nBlockAlign = blockAlign
          ..wBitsPerSample = 16
          ..cbSize = 0;

        final rc = waveInOpen(phwi, _waveMapper, wfx, 0, 0, 0);
        if (rc != 0 || phwi.value == 0) return false;
        _hWaveIn = phwi.value;
      } finally {
        _WinHeap.free(phwi);
        _WinHeap.free(wfx);
      }

      final bufBytes = (sampleRate ~/ 50) * channels * 2;
      final hdrSize = ffi.sizeOf<_WaveHdr>();
      for (var i = 0; i < _numBuffers; i++) {
        final data = _WinHeap.allocBytes<ffi.Uint8>(bufBytes);
        final hdr = _WinHeap.allocBytes<_WaveHdr>(ffi.sizeOf<_WaveHdr>());
        hdr.ref
          ..lpData = data
          ..dwBufferLength = bufBytes
          ..dwBytesRecorded = 0
          ..dwFlags = 0;
        if (prepare(_hWaveIn, hdr, hdrSize) != 0 ||
            _addBuffer(_hWaveIn, hdr, hdrSize) != 0) {
          stop();
          return false;
        }
        _buffers.add(data);
        _headers.add(hdr);
      }

      if (waveStart(_hWaveIn) != 0) {
        stop();
        return false;
      }

      _pollTimer = Timer.periodic(const Duration(milliseconds: 10), (_) {
        if (_hWaveIn == 0) return;
        for (final hdr in _headers) {
          if ((hdr.ref.dwFlags & _whdrDone) != 0) {
            final recorded = hdr.ref.dwBytesRecorded;
            if (recorded > 0) {
              final copy = Uint8List.fromList(
                hdr.ref.lpData.asTypedList(recorded),
              );
              onFrame(copy);
            }
            hdr.ref.dwBytesRecorded = 0;
            hdr.ref.dwFlags &= ~_whdrDone;
            _addBuffer(_hWaveIn, hdr, hdrSize);
          }
        }
      });
      return true;
    } on Object {
      stop();
      return false;
    }
  }

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
    final h = _hWaveIn;
    _hWaveIn = 0;
    if (h != 0) {
      try {
        _reset(h);
        final hdrSize = ffi.sizeOf<_WaveHdr>();
        for (final hdr in _headers) {
          _unprepare(h, hdr, hdrSize);
        }
        _close(h);
      } on Object {
        // Ignore teardown errors.
      }
    }
    for (final hdr in _headers) {
      _WinHeap.free(hdr);
    }
    for (final data in _buffers) {
      _WinHeap.free(data);
    }
    _headers.clear();
    _buffers.clear();
  }
}

final class _WinHeap {
  static final ffi.DynamicLibrary _k32 = ffi.DynamicLibrary.open('kernel32.dll');
  static final int Function() _getProcessHeap = _k32
      .lookupFunction<ffi.IntPtr Function(), int Function()>('GetProcessHeap');
  static final ffi.Pointer<ffi.Void> Function(int, int, int) _heapAlloc = _k32
      .lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.IntPtr, ffi.Uint32, ffi.IntPtr),
        ffi.Pointer<ffi.Void> Function(int, int, int)
      >('HeapAlloc');
  static final int Function(int, int, ffi.Pointer<ffi.Void>) _heapFree = _k32
      .lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Uint32, ffi.Pointer<ffi.Void>),
        int Function(int, int, ffi.Pointer<ffi.Void>)
      >('HeapFree');

  static ffi.Pointer<T> allocBytes<T extends ffi.NativeType>(int byteCount) {
    // 0x00000008 = HEAP_ZERO_MEMORY
    return _heapAlloc(_getProcessHeap(), 0x00000008, byteCount).cast<T>();
  }

  static void free<T extends ffi.NativeType>(ffi.Pointer<T> ptr) {
    if (ptr.address != 0) {
      _heapFree(_getProcessHeap(), 0, ptr.cast<ffi.Void>());
    }
  }
}
