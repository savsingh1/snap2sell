import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../providers/app_state.dart';
import '../screens/main_scaffold.dart';
import '../screens/premium_screen.dart';
import '../screens/processing_screen.dart';

/// The freemium gate on starting a new listing: at the monthly free
/// cap with no verified entitlement, a new listing routes to the
/// Premium screen instead of the capture flow. Inert in an
/// unconfigured build (AppState.canStartNewListing is always true
/// there). Returns true when the capture flow may proceed.
bool _passesFreemiumGate(BuildContext context) {
  final appState = context.read<AppState>();
  if (appState.canStartNewListing) return true;
  Navigator.of(context).push(
    MaterialPageRoute(builder: (_) => const PremiumScreen()),
  );
  return false;
}

/// Shows the Camera / Gallery picker sheet used across the app.
Future<void> showCaptureSheet(BuildContext context) async {
  if (!_passesFreemiumGate(context)) return;
  final choice = await showModalBottomSheet<ImageSource>(
    context: context,
    // Shape and drag handle come from the theme's bottomSheetTheme.
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_rounded, size: 28),
              title: const Text('Take a Photo',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text('Snap the item right now'),
              onTap: () => Navigator.of(sheetContext).pop(ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_rounded, size: 28),
              title: const Text('Upload from Gallery',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text('Pick a photo you already took'),
              onTap: () => Navigator.of(sheetContext).pop(ImageSource.gallery),
            ),
          ],
        ),
      ),
    ),
  );
  if (choice != null && context.mounted) {
    await startCaptureFlow(context, choice);
  }
}

/// Pushes the Processing screen, then runs the AI pipeline.
/// If the user cancels the image picker, the Processing screen is popped.
Future<void> startCaptureFlow(BuildContext context, ImageSource source) async {
  if (!_passesFreemiumGate(context)) return;
  final appState = context.read<AppState>();
  final navigator = Navigator.of(context);
  navigator.push(
    MaterialPageRoute(builder: (_) => const ProcessingScreen()),
  );
  final item = await appState.pickAndAnalyze(source);
  if (item == null && navigator.canPop()) {
    // User cancelled the picker before analysis started.
    navigator.pop();
  }
  // Otherwise the Processing screen navigates onward by itself.
}

/// Returns to the main tab scaffold, clearing the listing flow stack.
void goHome(BuildContext context) {
  Navigator.of(context).pushAndRemoveUntil(
    MaterialPageRoute(builder: (_) => const MainScaffold()),
    (route) => false,
  );
}

/// Small helper for "coming soon" tiles.
void showComingSoon(BuildContext context, String feature) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('$feature is coming in a future update.')),
  );
}
