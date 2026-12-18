#ifndef RUNNER_RDP_AUDIO_H_
#define RUNNER_RDP_AUDIO_H_

namespace medlink {

// Registers an rdpsnd device backend backed by ALSA. The backend is loaded
// through FreeRDP's addin provider with the subsystem name "medlink", so no
// link-time dependency on ALSA is needed: libasound is opened at runtime and
// audio is skipped silently when it is not installed.
void RegisterAudioBackend();

}  // namespace medlink

#endif  // RUNNER_RDP_AUDIO_H_
