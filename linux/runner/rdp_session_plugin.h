#ifndef RDP_SESSION_PLUGIN_H_
#define RDP_SESSION_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS

/// Registers the embedded RDP session plugin.
///
/// The plugin exposes the `com.medlinkconnect/rdp_session` method channel and
/// registers a Flutter pixel buffer texture that renders the remote desktop.
void rdp_session_plugin_register_with_registrar(FlPluginRegistrar* registrar);

G_END_DECLS

#endif  // RDP_SESSION_PLUGIN_H_
