/// Phones and desktops run Zend as itself; there is no frame around it.
bool runningInZendFrame() => false;

/// Nothing to leave.
void leaveZendFrame() {}

/// Only the web build has a pointer to ask about.
bool touchFirstDevice() => false;

/// No frame, so nowhere to come back to.
String? zendFrameReturnUrl() => null;

/// No frame, so no outer window.
void navigateZendFrameWindow(String url) {}
