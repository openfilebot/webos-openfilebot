import '../core/errors.dart';
import '../core/format.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import '../state/opening.dart';

/// Everything the app says, in one place. Plain words: nobody in the room should need to know what
/// a wallet, a chain or a gate is, except where the wallet itself is the subject.
String roomName(MediaKind kind) => switch (kind) {
      MediaKind.video => 'Video',
      MediaKind.audio => 'Audio',
      MediaKind.image => 'Pictures',
      MediaKind.document => 'Documents',
      MediaKind.other => 'Other files',
    };

String roomCount(MediaKind kind, int count, int opens) {
  if (count == 0) return 'Nothing here yet';
  final what = switch (kind) {
    MediaKind.video => counted(count, 'video', 'videos'),
    MediaKind.audio => counted(count, 'recording', 'recordings'),
    MediaKind.image => counted(count, 'picture', 'pictures'),
    MediaKind.document => counted(count, 'document', 'documents'),
    MediaKind.other => counted(count, 'file', 'files'),
  };
  if (kind == MediaKind.other || opens == 0) return what;
  return opens == count ? '$what, open to you' : '$what, $opens open to you';
}

String emptyRoom(MediaKind kind, {required bool filtered}) => filtered
    ? 'Nothing here is open to you yet. Choose “Everything” to see what there is.'
    : switch (kind) {
        MediaKind.other => 'No other kinds of file have been published.',
        _ => 'Nothing has been published here yet. Records come and go, so look in again.',
      };

/// One word or two about whether it opens, for lists.
String accessWord(MediaItem item, Access access, {required bool signedIn}) => switch (access) {
      Access.open => 'Open to all',
      Access.member => 'Open to you',
      Access.notMember => 'Members only',
      Access.notYetOpen => 'Not open yet',
      Access.unknown when item.recordUnreadable => 'Needs a newer version',
      Access.unknown => signedIn ? 'Not checked' : 'Members only',
    };

String typeName(MediaItem item) => switch (item.mime) {
      'application/pdf' => 'PDF',
      'text/markdown' => 'Markdown',
      'text/plain' => 'Text',
      null => 'Unknown type',
      final mime? => mime.split('/').last.replaceFirst('x-', '').toUpperCase(),
    };

typedef DoorWords = ({String heading, String text});

DoorWords shutWords(
  ShutReason reason, {
  required String? community,
  required bool pdf,
  bool isDeviceWallet = false,
}) {
  final members = community == null ? 'members of its community' : 'members of $community';
  return switch (reason) {
    ShutReason.signIn => (
        heading: 'Only members can open this',
        text: 'It is for $members. Sign in with your phone or use this TV, and the TV will check.',
      ),
    ShutReason.notMember => (
        heading: 'This wallet is not a member',
        text: isDeviceWallet
            ? 'It is for $members, and this TV’s wallet does not hold what that takes. Send the '
                'community’s tokens to this TV’s address, or sign out to use your phone.'
            : 'It is for $members, and the wallet signed in here does not hold what that takes. '
                'To use another wallet, sign out first.',
      ),
    ShutReason.notYetOpen => (
        heading: 'Not open yet',
        text: 'This part opens once its community has grown enough. There is nothing you need to '
            'do. Look in again later.',
      ),
    ShutReason.couldNotCheck => (
        heading: 'Could not check',
        text: 'The TV could not find out whether you are a member. This says nothing about your '
            'membership.',
      ),
    ShutReason.newerVersion => (
        heading: 'Made for a newer version',
        text: 'This was published with a rule this app does not know. An update may open it.',
      ),
    ShutReason.notForTv => (
        heading: 'This TV cannot show it',
        text: pdf
            ? 'This version of the app was built without PDF pages. You can open it with Haven on '
                'another device.'
            : 'It is not a video, recording, picture or document. You can open it with Haven on '
                'another device.',
      ),
  };
}

String taskWords(DoorTask task) => switch (task) {
      DoorTask.checking => 'Checking your membership',
      DoorTask.finding => 'Finding the file',
      DoorTask.unlocking => 'Opening',
    };

const askPhoneWords = (
  heading: 'Your phone needs to agree',
  text: 'Your wallet will ask you to sign a message. It is free, moves nothing, and opens '
      'everything from this community for a while.',
);

const waitingWords = (
  heading: 'Look at your phone',
  text: 'Open your wallet and approve the request. This screen carries on by itself.',
);

/// One sentence about what failed, and one about what to do.
DoorWords errorWords(HavenException error) => switch (error.code) {
      HavenErrorCode.network => (
          heading: 'No connection',
          text: 'The TV could not reach the network. Check that it is online and try again.',
        ),
      HavenErrorCode.rateLimited => (
          heading: 'Too many requests',
          text: 'The public index is asking everyone to slow down. Try again in a minute.',
        ),
      HavenErrorCode.badResponse => (
          heading: 'That did not work',
          text: 'A service gave an answer the TV did not understand. Try again in a while.',
        ),
      HavenErrorCode.walletNotConnected => (
          heading: 'Not signed in',
          text: 'The connection to your phone has ended. Sign in again to carry on.',
        ),
      HavenErrorCode.walletLacksNetwork => (
          heading: 'Your wallet left out a network',
          text: 'It did not share ${error.detail} with the TV. Sign out, sign in again, and '
              'allow ${error.detail} on your phone.',
        ),
      HavenErrorCode.signingRejected => (
          heading: 'Declined on the phone',
          text: 'Nothing was signed. Try again if that was not what you meant.',
        ),
      HavenErrorCode.signingTimedOut => (
          heading: 'No answer from the phone',
          text: 'Make sure your wallet is open and online, and try again.',
        ),
      HavenErrorCode.notAMember => (
          heading: 'This wallet is not a member',
          text: 'The wallet signed in here does not hold what membership takes.',
        ),
      HavenErrorCode.membershipUnknown => (
          heading: 'Could not check',
          text: 'The TV could not find out whether you are a member. Try again.',
        ),
      HavenErrorCode.marketCapNotReached => (
          heading: 'Not open yet',
          text: 'This part opens once its community has grown enough.',
        ),
      HavenErrorCode.unsupportedGate => (
          heading: 'The rule cannot be read',
          text: 'Whoever published this gave it a rule that does not make sense.',
        ),
      HavenErrorCode.keyServiceFailed => (
          heading: 'No key today',
          text: 'The key service could not help just now. Try again in a while.',
        ),
      HavenErrorCode.keyRejected => (
          heading: 'The key did not fit',
          text: 'The file was not opened. Try again, and approve with the wallet shown here.',
        ),
      HavenErrorCode.pieceUnavailable => (
          heading: 'The file is not there',
          text: 'Nobody is storing it within reach right now. It may come back.',
        ),
      HavenErrorCode.decryptFailed => (
          heading: 'The file is damaged',
          text: 'Part of it failed its safety check, so it was not used.',
        ),
      HavenErrorCode.unsupportedFormat => (
          heading: 'The TV cannot read this file',
          text: 'It is stored in a way this app does not know. Another device may open it.',
        ),
      HavenErrorCode.nativeLibraryMissing => (
          heading: 'This copy of the app is incomplete',
          text: 'It was built without a part it needs. Please install it again.',
        ),
      HavenErrorCode.storage => (
          heading: 'The TV has no room',
          text: 'The app could not store its settings. Remove an app you do not use and try again.',
        ),
      HavenErrorCode.cancelled => (heading: 'Stopped', text: 'Nothing was changed.'),
    };

/// Playing failed after the file was opened, so the player gives the only clue.
const playerWords = (
  heading: 'It will not play',
  text: 'The TV could not play this file. It may use a format this TV does not know.',
);

const privacyText = [
  'What you open, play or search for is never sent to us or to anyone else. There are no '
      'accounts, no advertising and no measuring of use.',
  'When you sign in with a phone, your private key stays on your phone. If you choose “Use this '
      'TV”, a wallet key is created on this TV instead; because webOS has no hardware key store, '
      'its recovery secret is protected only by this app’s local encryption key, so keep only '
      'what you need for watching here. Signing out removes unlocked community keys; removing '
      'the TV wallet or uninstalling the app removes everything.',
  'To work, the app contacts the public index, public blockchain nodes, the key service, the '
      'relay that connects your phone (when using a phone wallet), and the hosts that store '
      'files. Like any website, they can see this TV’s internet address and what was asked of '
      'them.',
];
