import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';

/// Receives a real-time 16-bit signed little-endian PCM microphone stream over
/// [LinkMethods.micStream] from a paired BaoLink client and plays/injects it
/// into the host computer's virtual audio cable (if installed) or audio sink.
class MicHostService {
  MicHostService({this.onFrameForTest});

  final void Function(Uint8List frame, int sampleRate, int channels)?
      onFrameForTest;

  LinkChannel? _activeChannel;
  StreamSubscription<Uint8List>? _sub;
  Process? _linuxPlayer;
  _WinMmWaveOutSink? _winSink;
  bool _disposed = false;

  Future<Map<String, Object?>> handleChannel(
    LinkPeer peer,
    Map<String, Object?> params,
    LinkChannel channel,
  ) async {
    if (_disposed) {
      throw const LinkRemoteException('disabled', 'Mic host service disposed');
    }
    await stopAll();

    final rate = ((params['rate'] as num?)?.toInt() ?? 48000).clamp(8000, 96000);
    final channels = ((params['channels'] as num?)?.toInt() ?? 1).clamp(1, 2);

    _activeChannel = channel;
    String endpoint = 'test';
    if (onFrameForTest == null) {
      if (Platform.isWindows) {
        final sink = _WinMmWaveOutSink(sampleRate: rate, channels: channels);
        if (sink.open()) {
          _winSink = sink;
          endpoint = sink.endpointName;
        }
      } else if (Platform.isLinux) {
        try {
          _linuxPlayer = await Process.start('pacat', [
            '--raw',
            '--format=s16le',
            '--rate=$rate',
            '--channels=$channels',
            '--latency-msec=25',
          ]);
          _linuxPlayer!.stderr.listen((_) {}, onError: (Object _) {});
          endpoint = 'pulseaudio';
        } on Object {
          // Best-effort Linux audio playback sink.
        }
      }
    }

    _sub = channel.incoming.listen(
      (frame) {
        if (frame.isEmpty) return;
        onFrameForTest?.call(frame, rate, channels);
        _winSink?.write(frame);
        _linuxPlayer?.stdin.add(frame);
      },
      onError: (Object _) => unawaited(stopAll()),
      onDone: () => unawaited(stopAll()),
    );

    return {
      'ok': true,
      'rate': rate,
      'channels': channels,
      'endpoint': endpoint,
    };
  }

  Future<void> stopAll() async {
    final sub = _sub;
    _sub = null;
    await sub?.cancel();

    _winSink?.close();
    _winSink = null;

    final proc = _linuxPlayer;
    _linuxPlayer = null;
    if (proc != null) {
      try {
        await proc.stdin.close();
      } on Object {
        // Best-effort cleanup.
      }
      proc.kill(ProcessSignal.sigterm);
    }

    final ch = _activeChannel;
    _activeChannel = null;
    if (ch != null && !ch.isClosed) {
      await ch.close();
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(stopAll());
  }
}

final class _WaveOutCapsW extends ffi.Struct {
  @ffi.Uint16()
  external int wMid;
  @ffi.Uint16()
  external int wPid;
  @ffi.Uint32()
  external int vDriverVersion;
  @ffi.Array(32)
  external ffi.Array<ffi.Uint16> szPname;
  @ffi.Uint32()
  external int dwFormats;
  @ffi.Uint16()
  external int wChannels;
  @ffi.Uint16()
  external int wReserved1;
  @ffi.Uint32()
  external int dwSupport;
}

final class _OutWaveFormatEx extends ffi.Struct {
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

final class _OutWaveHdr extends ffi.Struct {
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
  external ffi.Pointer<_OutWaveHdr> lpNext;
  @ffi.IntPtr()
  external int reserved;
}

typedef _WaveOutGetNumDevsNative = ffi.Uint32 Function();
typedef _WaveOutGetNumDevsDart = int Function();

typedef _WaveOutGetDevCapsWNative = ffi.Uint32 Function(
  ffi.IntPtr uDeviceID,
  ffi.Pointer<_WaveOutCapsW> pwoc,
  ffi.Uint32 cbwoc,
);
typedef _WaveOutGetDevCapsWDart = int Function(
  int uDeviceID,
  ffi.Pointer<_WaveOutCapsW> pwoc,
  int cbwoc,
);

typedef _WaveOutOpenNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.IntPtr> phwo,
  ffi.Uint32 uDeviceID,
  ffi.Pointer<_OutWaveFormatEx> pwfx,
  ffi.IntPtr dwCallback,
  ffi.IntPtr dwInstance,
  ffi.Uint32 fdwOpen,
);
typedef _WaveOutOpenDart = int Function(
  ffi.Pointer<ffi.IntPtr> phwo,
  int uDeviceID,
  ffi.Pointer<_OutWaveFormatEx> pwfx,
  int dwCallback,
  int dwInstance,
  int fdwOpen,
);

typedef _WaveOutHdrNative = ffi.Uint32 Function(
  ffi.IntPtr hwo,
  ffi.Pointer<_OutWaveHdr> pwh,
  ffi.Uint32 cbwh,
);
typedef _WaveOutHdrDart = int Function(
  int hwo,
  ffi.Pointer<_OutWaveHdr> pwh,
  int cbwh,
);

typedef _WaveOutHandleNative = ffi.Uint32 Function(ffi.IntPtr hwo);
typedef _WaveOutHandleDart = int Function(int hwo);

class _WinMmWaveOutSink {
  _WinMmWaveOutSink({required this.sampleRate, required this.channels});

  final int sampleRate;
  final int channels;

  static const int _waveFormatPcm = 1;
  static const int _waveMapper = 0xFFFFFFFF;
  static const int _whdrDone = 0x00000001;
  static const int _whdrPrepared = 0x00000002;
  static const int _poolSize = 12;

  int _hWaveOut = 0;
  String endpointName = 'default';
  final List<(ffi.Pointer<_OutWaveHdr>, ffi.Pointer<ffi.Uint8>, int)> _pool =
      [];
  int _cursor = 0;

  late final _WaveOutHdrDart _prepare;
  late final _WaveOutHdrDart _write;
  late final _WaveOutHdrDart _unprepare;
  late final _WaveOutHandleDart _reset;
  late final _WaveOutHandleDart _close;

  bool open() {
    try {
      final winmm = ffi.DynamicLibrary.open('winmm.dll');
      final getNum = winmm
          .lookupFunction<_WaveOutGetNumDevsNative, _WaveOutGetNumDevsDart>(
            'waveOutGetNumDevs',
          );
      final getCaps = winmm
          .lookupFunction<_WaveOutGetDevCapsWNative, _WaveOutGetDevCapsWDart>(
            'waveOutGetDevCapsW',
          );
      final waveOpen = winmm
          .lookupFunction<_WaveOutOpenNative, _WaveOutOpenDart>('waveOutOpen');
      _prepare = winmm.lookupFunction<_WaveOutHdrNative, _WaveOutHdrDart>(
        'waveOutPrepareHeader',
      );
      _write = winmm.lookupFunction<_WaveOutHdrNative, _WaveOutHdrDart>(
        'waveOutWrite',
      );
      _unprepare = winmm.lookupFunction<_WaveOutHdrNative, _WaveOutHdrDart>(
        'waveOutUnprepareHeader',
      );
      _reset = winmm.lookupFunction<_WaveOutHandleNative, _WaveOutHandleDart>(
        'waveOutReset',
      );
      _close = winmm.lookupFunction<_WaveOutHandleNative, _WaveOutHandleDart>(
        'waveOutClose',
      );

      var targetId = _waveMapper;
      final count = getNum();
      final caps = _WinHeap.allocBytes<_WaveOutCapsW>(ffi.sizeOf<_WaveOutCapsW>());
      try {
        final cb = ffi.sizeOf<_WaveOutCapsW>();
        for (var i = 0; i < count; i++) {
          if (getCaps(i, caps, cb) == 0) {
            final units = <int>[];
            for (var c = 0; c < 32; c++) {
              final ch = caps.ref.szPname[c];
              if (ch == 0) break;
              units.add(ch);
            }
            final name = String.fromCharCodes(units).trim();
            final lower = name.toLowerCase();
            if (lower.contains('cable input') ||
                lower.contains('vb-audio') ||
                lower.contains('voicemeeter')) {
              targetId = i;
              endpointName = name;
              break;
            }
          }
        }
      } finally {
        _WinHeap.free(caps);
      }

      final phwo = _WinHeap.allocBytes<ffi.IntPtr>(ffi.sizeOf<ffi.IntPtr>());
      final wfx = _WinHeap.allocBytes<_OutWaveFormatEx>(ffi.sizeOf<_OutWaveFormatEx>());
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
        if (waveOpen(phwo, targetId, wfx, 0, 0, 0) != 0 || phwo.value == 0) {
          return false;
        }
        _hWaveOut = phwo.value;
      } finally {
        _WinHeap.free(phwo);
        _WinHeap.free(wfx);
      }
      return true;
    } on Object {
      close();
      return false;
    }
  }

  void write(Uint8List pcm) {
    final h = _hWaveOut;
    if (h == 0 || pcm.isEmpty) return;
    final hdrSize = ffi.sizeOf<_OutWaveHdr>();

    if (_pool.length < _poolSize) {
      final cap = pcm.length < 4096 ? 4096 : pcm.length;
      final ptr = _WinHeap.allocBytes<ffi.Uint8>(cap);
      final hdr = _WinHeap.allocBytes<_OutWaveHdr>(ffi.sizeOf<_OutWaveHdr>());
      ptr.asTypedList(pcm.length).setAll(0, pcm);
      hdr.ref
        ..lpData = ptr
        ..dwBufferLength = pcm.length
        ..dwFlags = 0;
      if (_prepare(h, hdr, hdrSize) == 0) {
        _write(h, hdr, hdrSize);
        _pool.add((hdr, ptr, cap));
      } else {
        _WinHeap.free(hdr);
        _WinHeap.free(ptr);
      }
      return;
    }

    for (var attempt = 0; attempt < _pool.length; attempt++) {
      final idx = (_cursor + attempt) % _pool.length;
      var (hdr, ptr, cap) = _pool[idx];
      final flags = hdr.ref.dwFlags;
      if ((flags & _whdrDone) != 0 || (flags & _whdrPrepared) == 0) {
        if ((flags & _whdrPrepared) != 0) {
          _unprepare(h, hdr, hdrSize);
        }
        if (cap < pcm.length) {
          _WinHeap.free(ptr);
          cap = pcm.length;
          ptr = _WinHeap.allocBytes<ffi.Uint8>(cap);
        }
        ptr.asTypedList(pcm.length).setAll(0, pcm);
        hdr.ref
          ..lpData = ptr
          ..dwBufferLength = pcm.length
          ..dwFlags = 0;
        if (_prepare(h, hdr, hdrSize) == 0) {
          _write(h, hdr, hdrSize);
        }
        _pool[idx] = (hdr, ptr, cap);
        _cursor = (idx + 1) % _pool.length;
        return;
      }
    }
  }

  void close() {
    final h = _hWaveOut;
    _hWaveOut = 0;
    if (h != 0) {
      try {
        _reset(h);
        final hdrSize = ffi.sizeOf<_OutWaveHdr>();
        for (final (hdr, _, _) in _pool) {
          if ((hdr.ref.dwFlags & _whdrPrepared) != 0) {
            _unprepare(h, hdr, hdrSize);
          }
        }
        _close(h);
      } on Object {
        // Best-effort cleanup.
      }
    }
    for (final (hdr, ptr, _) in _pool) {
      _WinHeap.free(hdr);
      _WinHeap.free(ptr);
    }
    _pool.clear();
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
