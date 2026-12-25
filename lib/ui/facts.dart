import 'package:flutter/widgets.dart';

import '../core/format.dart';
import '../domain/media_item.dart';
import '../state/membership.dart';
import 'copy.dart';
import 'look.dart';

/// What is known about an item, most useful first. Anything unknown is left out, not guessed.
List<String> factsOf(MediaItem item, Membership membership, {DateTime? now}) {
  final part = item.drip;
  final gate = item.record?.gate ?? item.gate;
  final community = gate == null ? null : membership.nameOf(gate);
  return [
    if (item.duration case final length?) spokenLength(length),
    if (part?.total case final total?) 'Part ${part!.index + 1} of $total',
    typeName(item),
    if (item.sizeBytes case final bytes?) fileSize(bytes),
    if (item.creator case final creator?) 'By $creator',
    if (community != null) 'For members of $community',
    if (item.createdAt case final date?) fullDate(date),
    if (leaving(item.expiresAt, now ?? DateTime.now()) case final leaving?) leaving,
  ];
}

/// Whether it opens, then the facts, one to a line.
class FactColumn extends StatelessWidget {
  const FactColumn({
    super.key,
    required this.item,
    required this.membership,
    required this.signedIn,
    this.color = Palette.chalk,
    this.softColor = Palette.dust,
    this.lines = 2,
  });

  final MediaItem item;
  final Membership membership;
  final bool signedIn;
  final Color color;
  final Color softColor;

  /// How many lines one fact may take.
  final int lines;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(accessWord(item, membership.accessOf(item), signedIn: signedIn),
              style: Lettering.body.copyWith(color: color, fontWeight: FontWeight.w700)),
          const SizedBox(height: Space.unit),
          for (final fact in factsOf(item, membership))
            Padding(
              padding: const EdgeInsets.only(top: Space.unit),
              child: Text(fact,
                  maxLines: lines,
                  overflow: TextOverflow.ellipsis,
                  style: Lettering.small.copyWith(color: softColor)),
            ),
        ],
      );
}
