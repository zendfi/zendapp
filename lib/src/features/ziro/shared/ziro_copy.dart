/// Every string Ziro shows (design.md §12), in one place. Follows the
/// workspace rule `user-facing-language`.
library;

import 'package:flutter/services.dart' show PlatformException;

import '../../../models/api_exceptions.dart';

abstract final class ZiroCopy {
  static const failed = "That didn't go through. Try again.";
  static const scanUnclear = "We couldn't read your palm clearly. Hold it still in good light and scan again.";
  static const stillFinishing = 'Almost done, but it is taking longer than usual. Tap again to finish.';
  static const holdPalm = 'Hold up either palm';
  static const handsLength = 'Hold your palm about 20 cm from the camera';
  static const holdStill = 'Hold still';
  static const checking = "Checking it's you";
  static const notFound = "We couldn't find you";
  static const tryAgain = 'Try again';
  static const payAnotherWay = 'Pay another way';
  static const notEnough = 'Not enough in your Zend for this.';
  static const paused = 'ZendID is paused. Turn it back on in your Zend app.';
  static const unconfirmed = "We couldn't confirm this payment. Check Payments before charging again.";
  static const onHold = "ZendID is on hold while we look into something. Contact support and we'll help.";
  static const deviceLost = 'This phone needs to be set up again to take payments.';
  static const unavailable = "ZendID isn't available right now. Try again soon.";
  static const notReady = "ZendID isn't ready yet. Try again in a moment.";
  static const paid = 'Paid';
  // Paying from your own phone.
  static const payWithPalm = 'Pay with your palm';
  static const onePalm = 'Hold up one palm to your camera';
  static const ownNoMatch = "That didn't match. Try again with the same hand you set up.";
  static const rescanFirst = 'Scan your palms again in ZendID to pay from your phone.';
  static const youPaid = 'You paid';
  static const payingOnPhone = 'Paying on their phone…';
  // The till's two ways to pay.
  static const tabPalm = 'Your palm';
  static const tabPhone = 'Your phone';
  static const scanWithZend = 'Scan this with Zend on your phone';
  static String thanks(String firstName) => 'Thanks, $firstName';
  static const nextCustomer = 'Next customer';
  static const notYou = 'Not you? Cancel';
  static const safetyStop =
      "We stopped this because something didn't look right. Your money hasn't moved.";
  static const duplicatePalm =
      'This palm is already set up for ZendID on another Zend account.';
  static const duplicatePalmTitle = 'This palm is already in use';
  static const duplicatePalmHelp =
      "It's set up for ZendID on another Zend account. If that account is yours, sign in to it and "
      "turn ZendID off, then come back here. If you can't get into it any more, or you've never set "
      "up ZendID, contact support and we'll sort it out.";
  static const brightness =
      'Turn your screen brightness all the way up so palms read well.';

  static String charge(String amount) => 'Charge $amount';
  static String hi(String firstName) => 'Hi $firstName';
  static String enterPin(String amount, String merchant) =>
      'Enter your ZendID PIN to pay $amount to $merchant';
  static String zirofee(String amount) => 'Ziro fee $amount';
  static String pinWrong(int left) => left == 1
      ? "That PIN didn't match. 1 try left."
      : "That PIN didn't match. $left tries left.";
}

/// Plain copy for a guide code from the palm camera (contracts §6).
String ziroGuideCopy(String code) => switch (code) {
  'show_palm' => ZiroCopy.holdPalm,
  'move_closer' => 'Move your hand a little closer',
  'move_back' => 'Move your hand a little further away',
  'too_dark' => 'Find a bit more light',
  'too_bright' => 'Move out of the bright light',
  'hold_still' => ZiroCopy.holdStill,
  'other_hand' => 'Now show your other hand',
  'center_palm' => 'Move your palm into the frame',
  'open_hand' => 'Open your hand flat',
  'flat_palm' => 'Turn your palm flat to the camera',
  'palm_side' => 'Turn your palm to the camera',
  'ok' => 'Got it',
  _ => ZiroCopy.holdPalm,
};

/// Plain copy for a camera error event (contracts §6).
String ziroCameraErrorCopy(String code) => switch (code) {
  'camera_denied' => 'Zend needs the camera to read palms. Allow it in Settings.',
  'timeout' => "We couldn't read a palm in time. Try again.",
  'camera_failed' => "The camera didn't start. Close other apps or tabs using it, then try again.",
  _ => ZiroCopy.failed,
};

/// Copy for a `refused` result. The enclave's own `message` wins when it
/// sends one; these cover an empty message.
String ziroRefusedCopy(String code, String message) {
  // The app's words win for a pause: the enclave's copy only changes with a new image.
  if (code == 'PAUSED') return ZiroCopy.paused;
  if (message.trim().isNotEmpty) return message.trim();
  return switch (code) {
    'INSUFFICIENT' => ZiroCopy.notEnough,
    'PAUSED' => ZiroCopy.paused,
    'LIMIT' => 'This is over the limit set for ZendID.',
    'EXPIRED' => 'That took too long. Try again.',
    _ => ZiroCopy.failed,
  };
}

/// A refusal or failure with its words already chosen for people.
class ZiroException implements Exception {
  const ZiroException(this.message, {this.code});
  final String message;
  final String? code;
  @override
  String toString() => message;
}

/// Thrown when the phone refused to sign or send what it was given.
class ZiroSafetyStop extends ZiroException {
  const ZiroSafetyStop([this.reason = '']) : super(ZiroCopy.safetyStop);

  /// For logs and tests; never shown.
  final String reason;
}

/// Words for any error a Ziro screen catches. Core and the enclave write
/// their `message` for people (contracts §0), so it is shown when present.
String ziroErrorText(Object e) {
  if (e is ZiroException) return e.message;
  if (e is PlatformException) return ziroCameraErrorCopy(e.code);
  if (e is ApiException) {
    // The matcher or ZendID as a whole is down: say so, instead of a generic failure.
    if (e.errorCode == 'ZIRO_UNAVAILABLE' || e.errorCode == 'ENCLAVE_UNAVAILABLE') return ZiroCopy.unavailable;
    if (e.statusCode < 500 && e.rawMessage.trim().isNotEmpty) {
      return e.rawMessage.trim();
    }
    return e.statusCode >= 500 ? ZiroCopy.failed : e.userMessage;
  }
  if (e is ZendException) return e.userMessage;
  return ZiroCopy.failed;
}
