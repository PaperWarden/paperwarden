import 'package:flutter/foundation.dart';

/// Whether this platform has the service that the tools' engines run in.
///
/// Android has it (#59). iOS does not (ADR-0010), so there a tool that needs
/// it is shown as [notOnIphone] rather than failing after a file is chosen.
bool get hasEngineService => defaultTargetPlatform != TargetPlatform.iOS;

/// Whether this platform can open a listed document again, which the list of
/// papers needs (ADR-0009). iOS has no `dev.paperwarden/library` channel yet.
bool get canListPapers => defaultTargetPlatform != TargetPlatform.iOS;

/// The label on what [hasEngineService] turns off.
const notOnIphone = 'Not on iPhone yet';
