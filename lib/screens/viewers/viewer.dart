import 'package:flutter/widgets.dart';

import '../../content/content_service.dart';
import '../../domain/media_kind.dart';
import '../../ui/copy.dart';
import '../../ui/look.dart';
import '../../ui/selectable.dart';
import 'audio_viewer.dart';
import 'pdf_viewer.dart';
import 'picture_viewer.dart';
import 'text_viewer.dart';
import 'video_viewer.dart';

/// The right viewer for an open file. The viewer closes it.
Widget viewerFor(ContentFile file, {required Duration startAt}) => switch (file.item.kind) {
      MediaKind.video => VideoViewer(file: file, startAt: startAt),
      MediaKind.audio => AudioViewer(file: file, startAt: startAt),
      MediaKind.image => PictureViewer(file: file),
      MediaKind.document when file.item.documentFormat == DocumentFormat.pdf =>
        PdfViewer(file: file),
      MediaKind.document => TextViewer(file: file),
      // `Opening` never opens these.
      MediaKind.other => const ViewerProblem(words: playerWords),
    };

/// Something went wrong after the door opened.
class ViewerProblem extends StatelessWidget {
  const ViewerProblem({super.key, required this.words, this.onRetry});

  final DoorWords words;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final retry = onRetry;
    return ColoredBox(
      color: Palette.soot,
      child: SafeFrame(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(words.heading, style: Lettering.title),
            const SizedBox(height: 2 * Space.unit),
            SizedBox(width: 1200, child: Text(words.text, style: Lettering.body)),
            const SizedBox(height: 4 * Space.unit),
            if (retry == null)
              const BackButtonLine(autofocus: true)
            else
              Wrap(
                spacing: 2 * Space.unit,
                runSpacing: 2 * Space.unit,
                children: [
                  TvButton(label: 'Try again', autofocus: true, onPressed: retry),
                  const BackButtonLine(),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
