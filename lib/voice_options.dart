/// One selectable TTS voice, classified by whether it needs the network
/// (cloud voices add latency, so the picker orders them last and labels them).
class VoiceOption {
  const VoiceOption({
    required this.name,
    required this.locale,
    required this.isNetwork,
  });

  final String name;
  final String locale;
  final bool isNetwork;
}

/// Classifies and orders the already-English-filtered raw voice maps returned
/// by `FlutterTts.getVoices`. Local (on-device) voices come first, then network
/// voices; each group is sorted by name. Network detection prefers an explicit
/// flag key if the platform provides one, else falls back to Google's voice
/// name convention (`…-network` vs `…-local`).
List<VoiceOption> classifyVoices(List<Map<String, String>> englishVoices) {
  const networkFlagKeys = [
    'network_required',
    'requiresNetwork',
    'is_network_connection_required',
  ];

  final options = englishVoices.map((v) {
    final name = v['name'] ?? '';
    final locale = v['locale'] ?? v['language'] ?? '';
    String? flag;
    for (final key in networkFlagKeys) {
      if (v.containsKey(key)) {
        flag = v[key];
        break;
      }
    }
    final isNetwork = flag != null
        ? flag.toLowerCase() == 'true'
        : name.toLowerCase().contains('network');
    return VoiceOption(name: name, locale: locale, isNetwork: isNetwork);
  }).toList();

  options.sort((a, b) {
    if (a.isNetwork != b.isNetwork) return a.isNetwork ? 1 : -1;
    return a.name.compareTo(b.name);
  });
  return options;
}
