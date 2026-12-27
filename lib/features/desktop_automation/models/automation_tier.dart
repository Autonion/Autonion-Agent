/// Configures how the AI sees the desktop screen based on hardware capability.
enum AutomationTier {
  /// Sends ONLY the accessibility tree as JSON text (fastest, cheapest).
  accessibilityOnly,

  /// Sends the tree and a reduced desktop image.
  treeWithThumbnail,

  /// Sends the tree and a higher resolution desktop image.
  treeWithFullScreenshot,
}

extension AutomationTierX on AutomationTier {
  String get displayName {
    switch (this) {
      case AutomationTier.accessibilityOnly:
        return 'Accessibility Text Only';
      case AutomationTier.treeWithThumbnail:
        return 'Tree + Thumbnail';
      case AutomationTier.treeWithFullScreenshot:
        return 'Tree + Full Screenshot';
    }
  }

  String get description {
    switch (this) {
      case AutomationTier.accessibilityOnly:
        return 'No desktop images are sent to the AI provider.';
      case AutomationTier.treeWithThumbnail:
        return 'Desktop thumbnails can be sent to the selected AI provider.';
      case AutomationTier.treeWithFullScreenshot:
        return 'Full desktop screenshots can be sent to the selected AI provider.';
    }
  }
}
