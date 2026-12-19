import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';

class PairedDesktop {
  const PairedDesktop({
    required this.key,
    required this.name,
    required this.kind,
    required this.system,
    required this.pairedAt,
    this.laptop = true,
    this.relays = const [],
    this.addrs = const [],
    this.direct = false,
    this.lastSeen,
  });

  factory PairedDesktop.fromJson(Map<String, Object?> json) => PairedDesktop(
    key: decodeKey(json['key']! as String),
    name: json['name'] as String? ?? 'BaoCode Desktop',
    kind: json['kind'] as String? ?? 'linux',
    system: json['system'] as String? ?? '',
    laptop: json['laptop'] as bool? ?? true,
    relays: [...?(json['relays'] as List?)?.whereType<String>()],
    addrs: [...?(json['addrs'] as List?)?.whereType<String>()],
    direct: json['direct'] == true,
    pairedAt: DateTime.fromMillisecondsSinceEpoch(
      json['pairedAt'] as int? ?? 0,
    ),
    lastSeen: switch (json['lastSeen']) {
      final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
      _ => null,
    },
  );

  final Uint8List key;
  final String name;
  final String kind;
  final String system;
  final bool laptop;
  final List<String> relays;
  final List<String> addrs;
  final bool direct;
  final DateTime pairedAt;
  final DateTime? lastSeen;

  String get id => deviceIdOf(key);
  String get fingerprint => fingerprintOf(key);

  LinkAddress get address => LinkAddress(
    id,
    relays: direct
        ? const []
        : filterActiveRelays(relays.isEmpty ? defaultLinkRelays : relays),
    addrs: addrs,
  );

  PairedDesktop copyWith({
    String? name,
    String? kind,
    String? system,
    bool? laptop,
    List<String>? relays,
    List<String>? addrs,
    bool? direct,
    DateTime? lastSeen,
  }) => PairedDesktop(
    key: key,
    name: name ?? this.name,
    kind: kind ?? this.kind,
    system: system ?? this.system,
    laptop: laptop ?? this.laptop,
    relays: relays ?? this.relays,
    addrs: addrs ?? this.addrs,
    direct: direct ?? this.direct,
    pairedAt: pairedAt,
    lastSeen: lastSeen ?? this.lastSeen,
  );

  Map<String, Object?> toJson() => {
    'key': encodeKey(key),
    'name': name,
    'kind': kind,
    'system': system,
    'laptop': laptop,
    'relays': relays,
    'addrs': addrs,
    if (direct) 'direct': true,
    'pairedAt': pairedAt.millisecondsSinceEpoch,
    'lastSeen': ?lastSeen?.millisecondsSinceEpoch,
  };
}

class PendingPairing {
  PendingPairing({
    required this.desktopKey,
    required this.device,
    required this.peer,
    required this.safetyDigits,
    required this.requiresHostApproval,
    required this.fallbackRelays,
    required this.fallbackAddrs,
    required this.fallbackDirect,
  });

  final Uint8List desktopKey;
  final DeviceInfo device;
  final LinkPeer peer;
  final List<String> safetyDigits;
  final bool requiresHostApproval;
  final List<String> fallbackRelays;
  final List<String> fallbackAddrs;
  final bool fallbackDirect;
  bool confirming = false;
  String? error;

  String get desktopId => deviceIdOf(desktopKey);
}

enum LinkClientPhase {
  initializing,
  unpaired,
  pairing,
  connecting,
  connected,
  reconnecting,
  error,
}

enum BaoLinkMainMode { workbench, remoteScreen }

typedef LinkNodeBinder = Future<LinkNode> Function(
  LinkIdentity identity,
  List<String> relays,
);
