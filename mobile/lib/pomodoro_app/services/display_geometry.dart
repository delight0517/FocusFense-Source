import 'dart:math' as math;
import 'dart:ui';

import 'package:screen_retriever/screen_retriever.dart';

/// Whether a saved widget origin keeps the whole widget inside the supplied
/// physical-display union. Used on both save and restore so a real secondary
/// monitor remains a valid persisted destination.
bool widgetPositionFitsWithin(Offset position, Size widgetSize, Rect bounds) =>
    position.dx >= bounds.left &&
    position.dy >= bounds.top &&
    position.dx + widgetSize.width <= bounds.right &&
    position.dy + widgetSize.height <= bounds.bottom;

Offset clampWidgetPosition(Offset position, Size widgetSize, Rect bounds) {
  const double margin = 16;
  final double minX = bounds.left + margin;
  final double minY = bounds.top + margin;
  final double maxX = math.max(minX, bounds.right - widgetSize.width - margin);
  final double maxY = math.max(
    minY,
    bounds.bottom - widgetSize.height - margin,
  );
  return Offset(position.dx.clamp(minX, maxX), position.dy.clamp(minY, maxY));
}

Offset? restoreWidgetPosition({
  required double? savedX,
  required double? savedY,
  required Size widgetSize,
  required Rect physicalBounds,
}) {
  if (savedX == null || savedY == null) return null;
  final Offset saved = Offset(savedX, savedY);
  if (!widgetPositionFitsWithin(saved, widgetSize, physicalBounds)) return null;
  return clampWidgetPosition(saved, widgetSize, physicalBounds);
}

/// Virtual desktop geometry expressed in the logical coordinate system used
/// by the current Flutter window and `window_manager.setBounds`.
class VirtualDisplayGeometry {
  const VirtualDisplayGeometry({
    required this.virtualBounds,
    required this.primaryBounds,
    required this.primaryLocalBounds,
    required this.displayCount,
    required this.excludedVirtualDisplayIds,
  });

  final Rect virtualBounds;
  final Rect primaryBounds;
  final Rect primaryLocalBounds;
  final int displayCount;
  final List<String> excludedVirtualDisplayIds;
}

/// Returns a centered window origin inside a verified physical display.
/// A too-small/invalid target returns null so callers can preserve the current
/// window position rather than falling back to an unverified OS primary.
Offset? centeredWindowPosition(Size windowSize, Rect physicalDisplayBounds) {
  if (!windowSize.width.isFinite ||
      !windowSize.height.isFinite ||
      windowSize.width <= 0 ||
      windowSize.height <= 0 ||
      !physicalDisplayBounds.left.isFinite ||
      !physicalDisplayBounds.top.isFinite ||
      !physicalDisplayBounds.width.isFinite ||
      !physicalDisplayBounds.height.isFinite ||
      physicalDisplayBounds.width < windowSize.width ||
      physicalDisplayBounds.height < windowSize.height) {
    return null;
  }
  return Offset(
    physicalDisplayBounds.left +
        (physicalDisplayBounds.width - windowSize.width) / 2,
    physicalDisplayBounds.top +
        (physicalDisplayBounds.height - windowSize.height) / 2,
  );
}

/// Converts each monitor's per-monitor logical coordinates back to native
/// desktop pixels, then into the single DPR coordinate space accepted by the
/// current Flutter window. `screen_retriever` scales each monitor using its
/// own DPI while `window_manager` scales the full union using the current
/// window's DPR; combining those values without conversion undercovers or
/// overshoots mixed-DPI secondary displays.
VirtualDisplayGeometry virtualDisplayGeometry({
  required List<Display> displays,
  required Display primaryDisplay,
  required double windowDevicePixelRatio,
  bool filterVirtualDisplays = false,
}) {
  final double windowScale = _validScale(windowDevicePixelRatio, fallback: 1);
  if (displays.isEmpty) throw StateError('no displays reported');

  final List<Display> physicalDisplays = displays
      .where((display) => !filterVirtualDisplays || !isVirtualDisplay(display))
      .toList(growable: false);
  // Keep a usable geometry if Windows exposes only virtual/remote displays.
  // When a physical display exists, virtual displays never affect widget
  // clamping, the red overlay bounds, or the content anchor.
  final List<Display> selectedDisplays = physicalDisplays.isEmpty
      ? displays
      : physicalDisplays;
  final List<String> excludedVirtualDisplayIds =
      !filterVirtualDisplays || physicalDisplays.isEmpty
      ? const <String>[]
      : displays
            .where(isVirtualDisplay)
            .map((display) => '${display.name ?? ''}:${display.id}')
            .toList(growable: false);
  final Display selectedPrimary =
      selectedDisplays.any((display) => _sameDisplay(display, primaryDisplay))
      ? selectedDisplays.firstWhere(
          (display) => _sameDisplay(display, primaryDisplay),
        )
      : selectedDisplays.first;

  final List<Rect> rects = selectedDisplays
      .map((display) => _displayRect(display, windowScale))
      .where((rect) => rect.width > 0 && rect.height > 0)
      .toList(growable: false);
  if (rects.isEmpty) throw StateError('no valid display bounds reported');

  final double left = rects
      .map((rect) => rect.left)
      .reduce((a, b) => a < b ? a : b);
  final double top = rects
      .map((rect) => rect.top)
      .reduce((a, b) => a < b ? a : b);
  final double right = rects
      .map((rect) => rect.right)
      .reduce((a, b) => a > b ? a : b);
  final double bottom = rects
      .map((rect) => rect.bottom)
      .reduce((a, b) => a > b ? a : b);
  final Rect virtualBounds = Rect.fromLTRB(left, top, right, bottom);
  final Rect requestedPrimary = _displayRect(selectedPrimary, windowScale);

  // If the primary query raced a hot-plug/display rearrangement and it no
  // longer fits the enumerated union, keep content centered in the actual
  // window instead of placing it at an offscreen coordinate.
  final bool primaryFits =
      requestedPrimary.left >= virtualBounds.left &&
      requestedPrimary.top >= virtualBounds.top &&
      requestedPrimary.right <= virtualBounds.right &&
      requestedPrimary.bottom <= virtualBounds.bottom;
  final Rect primaryBounds = primaryFits ? requestedPrimary : virtualBounds;

  return VirtualDisplayGeometry(
    virtualBounds: virtualBounds,
    primaryBounds: primaryBounds,
    primaryLocalBounds: primaryBounds.shift(
      Offset(-virtualBounds.left, -virtualBounds.top),
    ),
    displayCount: selectedDisplays.length,
    excludedVirtualDisplayIds: excludedVirtualDisplayIds,
  );
}

/// Identifies software/remote display adapters by their published Windows
/// monitor IDs and names. The user's VDD exposes monitor ID `MTT1337` and
/// Windows adapter ID `ROOT\\DISPLAY\\0000`; the remaining tokens cover
/// common Windows indirect, mirror, remote-desktop and VDD identifiers.
bool isVirtualDisplay(Display display) {
  final String identity = '${display.id} ${display.name ?? ''}'.toLowerCase();
  return identity.contains('mtt1337') ||
      identity.contains('vdd') ||
      identity.contains('virtual display') ||
      identity.contains('remote display') ||
      identity.contains('indirect display') ||
      identity.contains('root\\display') ||
      identity.contains('root\\rdpidd') ||
      identity.contains('iddcx');
}

bool _sameDisplay(Display a, Display b) =>
    (a.id.isNotEmpty && a.id == b.id) ||
    (a.name != null && a.name!.isNotEmpty && a.name == b.name);

Rect _displayRect(Display display, double windowScale) {
  final double monitorScale = _validScale(
    display.scaleFactor?.toDouble() ?? windowScale,
    fallback: windowScale,
  );
  final Offset logicalPosition = display.visiblePosition ?? Offset.zero;
  final Size logicalSize = display.size;

  // Round only after returning to native desktop pixels. This removes the
  // per-monitor rounding introduced by screen_retriever's logical values.
  final double leftPx = (logicalPosition.dx * monitorScale).roundToDouble();
  final double topPx = (logicalPosition.dy * monitorScale).roundToDouble();
  final double rightPx =
      ((logicalPosition.dx + logicalSize.width) * monitorScale).roundToDouble();
  final double bottomPx =
      ((logicalPosition.dy + logicalSize.height) * monitorScale)
          .roundToDouble();

  return Rect.fromLTRB(
    leftPx / windowScale,
    topPx / windowScale,
    rightPx / windowScale,
    bottomPx / windowScale,
  );
}

double _validScale(double value, {required double fallback}) =>
    value.isFinite && value > 0 ? value : fallback;
