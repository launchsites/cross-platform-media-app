/// Native plugin registration is automatic through Flutter's generated registrant.
/// Call the typed adapter in studio_platform_bridge, rather than these channels
/// from UI widgets. Device support remains unverified until native acceptance tests.
library;

const appleCaptureMethodChannel = 'media_workspace/apple';
const appleCaptureEventChannel = 'media_workspace/apple/events';
const appleCapturePreviewViewType = 'media_workspace/apple/preview';
