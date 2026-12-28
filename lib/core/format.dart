const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', //
  'August', 'September', 'October', 'November', 'December',
];

String _two(int value) => value.toString().padLeft(2, '0');

/// For reading at a glance: "1 h 24 min", "3 min", "40 s".
String spokenLength(Duration length) {
  if (length.inSeconds < 60) return '${length.inSeconds} s';
  final minutes = (length.inSeconds / 60).round();
  if (minutes < 60) return '$minutes min';
  final rest = minutes % 60;
  return rest == 0 ? '${minutes ~/ 60} h' : '${minutes ~/ 60} h $rest min';
}

/// For a running clock: "4:05", "1:24:05". Hours appear when [scale] needs them, so the figures
/// keep their width while something plays.
String clock(Duration position, {Duration? scale}) {
  final at = position.isNegative ? Duration.zero : position;
  final seconds = _two(at.inSeconds % 60);
  return at.inHours > 0 || (scale?.inHours ?? 0) > 0
      ? '${at.inHours}:${_two(at.inMinutes % 60)}:$seconds'
      : '${at.inMinutes}:$seconds';
}

/// "640 KB", "12 MB", "1.4 GB".
String fileSize(int bytes) {
  if (bytes < 1000) return '$bytes bytes';
  if (bytes < 999500) return '${(bytes / 1000).round()} KB';
  if (bytes < 999500000) return '${(bytes / 1000000).round()} MB';
  return '${(bytes / 1000000000).toStringAsFixed(1)} GB';
}

/// "12 December 2026".
String fullDate(DateTime date) {
  final local = date.toLocal();
  return '${local.day} ${_months[local.month - 1]} ${local.year}';
}

/// "Leaves today", "Leaves in 3 days". Null when that is more than three weeks away.
String? leaving(DateTime? expiresAt, DateTime now) {
  if (expiresAt == null) return null;
  final left = expiresAt.difference(now);
  if (left.isNegative || left.inHours < 24) return 'Leaves today';
  if (left.inDays == 1) return 'Leaves tomorrow';
  return left.inDays <= 21 ? 'Leaves in ${left.inDays} days' : null;
}

/// "0x1234…abcd".
String shortAddress(String address) => address.length < 12
    ? address
    : '${address.substring(0, 6)}…${address.substring(address.length - 4)}';

/// Base units as a person writes them: no trailing zeros, at most six places. A positive amount
/// too small to show reads "less than 0.000001" rather than a wrong "0".
String tokenAmount(BigInt units, int decimals) {
  final places = decimals.clamp(0, 36);
  final negative = units.isNegative;
  var digits = (negative ? -units : units).toRadixString(10);
  if (places > 0) {
    digits = digits.padLeft(places + 1, '0');
    var fraction = digits.substring(digits.length - places);
    if (fraction.length > 6) fraction = fraction.substring(0, 6);
    fraction = fraction.replaceAll(RegExp('0+\$'), '');
    digits = '${digits.substring(0, digits.length - places)}'
        '${fraction.isEmpty ? '' : '.$fraction'}';
  }
  final out = negative ? '-$digits' : digits;
  if (units > BigInt.zero && !out.contains('.')) {
    final whole = BigInt.tryParse(out);
    if (whole == BigInt.zero) return 'less than 0.000001';
  }
  return out;
}

/// "1 document", "24 documents".
String counted(int count, String one, String many) => '$count ${count == 1 ? one : many}';
