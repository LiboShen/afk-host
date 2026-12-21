/// Window information model for cross-platform window management.
///
/// Re-exports the shared wire DTOs from `afk_shared` so host code keeps
/// its existing import path while serialization stays single-sourced.
library;

export 'package:afk_shared/afk_shared.dart'
    show WindowBounds, WindowIconData, WindowInfo;
