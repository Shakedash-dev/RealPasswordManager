import 'package:material_ui/material_ui.dart';

/// Closes the route that owns [context], and only that route. A plain
/// `Navigator.pop` closes whatever is on top: a second tap, a timer firing
/// during the exit animation, or a repeated listener call would close the
/// screen underneath, and with it eventually the home screen (black app).
void popSelf<T extends Object?>(BuildContext context, [T? result]) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  if (route.isCurrent) {
    Navigator.of(context).pop<T>(result);
  } else {
    // Something was pushed on top (e.g. an approval prompt): drop this one
    // without touching the route above it.
    Navigator.of(context).removeRoute(route);
  }
}
