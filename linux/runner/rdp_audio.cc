#include "rdp_audio.h"

#ifdef MEDLINK_HAVE_FREERDP

#include <dlfcn.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <mutex>

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/rdpsnd.h>
#include <freerdp/codec/audio.h>
#include <winpr/wtypes.h>
#pragma GCC diagnostic pop

namespace medlink {
namespace {

// Minimal ALSA surface, resolved at runtime so packaging does not gain a hard
// dependency on libasound. Only the playback path used by rdpsnd is needed.
struct AlsaApi {
  using Pcm = struct _snd_pcm;
  using Open = int (*)(Pcm**, const char*, int, int);
  using SetParams = int (*)(Pcm*, int, int, unsigned int, unsigned int, int,
                            unsigned int);
  using Writei = long (*)(Pcm*, const void*, unsigned long);
  using Recover = int (*)(Pcm*, int, int);
  using Drain = int (*)(Pcm*);
  using Close = int (*)(Pcm*);
  using StrError = const char* (*)(int);

  void* handle = nullptr;
  Open open = nullptr;
  SetParams set_params = nullptr;
  Writei writei = nullptr;
  Recover recover = nullptr;
  Drain drain = nullptr;
  Close close = nullptr;
  StrError strerror = nullptr;

  bool valid() const {
    return open != nullptr && set_params != nullptr && writei != nullptr &&
           recover != nullptr && drain != nullptr && close != nullptr;
  }
};

constexpr int kPcmPlayback = 0;
constexpr int kPcmBlocking = 0;
constexpr int kFormatS16Le = 2;
constexpr int kAccessRwInterleaved = 3;

const AlsaApi& Alsa() {
  static const AlsaApi api = [] {
    AlsaApi loaded;
    loaded.handle = dlopen("libasound.so.2", RTLD_NOW | RTLD_LOCAL);
    if (loaded.handle == nullptr) {
      return loaded;
    }
    auto load = [&loaded](const char* name) {
      return dlsym(loaded.handle, name);
    };
    loaded.open = reinterpret_cast<AlsaApi::Open>(load("snd_pcm_open"));
    loaded.set_params =
        reinterpret_cast<AlsaApi::SetParams>(load("snd_pcm_set_params"));
    loaded.writei = reinterpret_cast<AlsaApi::Writei>(load("snd_pcm_writei"));
    loaded.recover =
        reinterpret_cast<AlsaApi::Recover>(load("snd_pcm_recover"));
    loaded.drain = reinterpret_cast<AlsaApi::Drain>(load("snd_pcm_drain"));
    loaded.close = reinterpret_cast<AlsaApi::Close>(load("snd_pcm_close"));
    loaded.strerror =
        reinterpret_cast<AlsaApi::StrError>(load("snd_strerror"));
    if (!loaded.valid()) {
      dlclose(loaded.handle);
      loaded = AlsaApi{};
    }
    return loaded;
  }();
  return api;
}

struct MedlinkAudioDevice {
  rdpsndDevicePlugin plugin;
  AlsaApi::Pcm* pcm = nullptr;
  UINT16 channels = 2;
  UINT16 block_align = 4;
};

MedlinkAudioDevice* Device(rdpsndDevicePlugin* device) {
  return reinterpret_cast<MedlinkAudioDevice*>(device);
}

BOOL AudioFormatSupported(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format) {
  if (device == nullptr || format == nullptr) {
    return FALSE;
  }
  // ALSA converts rates and channels for us; only plain 16-bit PCM is accepted
  // so the server never sends compressed formats we would have to decode.
  return format->wFormatTag == WAVE_FORMAT_PCM &&
         format->wBitsPerSample == 16 && format->nChannels >= 1 &&
         format->nChannels <= 2;
}

BOOL AudioOpen(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format,
               UINT32 latency) {
  if (device == nullptr || format == nullptr) {
    return FALSE;
  }
  const AlsaApi& alsa = Alsa();
  if (!alsa.valid()) {
    return FALSE;
  }
  MedlinkAudioDevice* audio = Device(device);
  if (audio->pcm != nullptr) {
    alsa.close(audio->pcm);
    audio->pcm = nullptr;
  }
  if (alsa.open(&audio->pcm, "default", kPcmPlayback, kPcmBlocking) < 0) {
    audio->pcm = nullptr;
    return FALSE;
  }
  const unsigned int channels =
      static_cast<unsigned int>(std::clamp<int>(format->nChannels, 1, 2));
  const unsigned int rate = static_cast<unsigned int>(
      std::clamp<UINT32>(format->nSamplesPerSec, 8000, 48000));
  // Latency in the addin args is milliseconds; ALSA expects microseconds.
  const unsigned int latency_us = std::max<UINT32>(latency, 80) * 1000;
  const int rc = alsa.set_params(audio->pcm, kFormatS16Le,
                                 kAccessRwInterleaved, channels, rate, 1,
                                 latency_us);
  if (rc < 0) {
    alsa.close(audio->pcm);
    audio->pcm = nullptr;
    return FALSE;
  }
  audio->channels = static_cast<UINT16>(channels);
  audio->block_align = static_cast<UINT16>(channels * 2);
  return TRUE;
}

UINT32 AudioGetVolume(rdpsndDevicePlugin* device) {
  (void)device;
  return 0xFFFFFFFF;
}

BOOL AudioSetVolume(rdpsndDevicePlugin* device, UINT32 value) {
  (void)device;
  (void)value;
  // Volume is handled by the local mixer; accepting the value keeps the
  // server from retrying the PDU.
  return TRUE;
}

UINT AudioPlay(rdpsndDevicePlugin* device, const BYTE* data, size_t size) {
  if (device == nullptr || data == nullptr || size == 0) {
    return 0;
  }
  MedlinkAudioDevice* audio = Device(device);
  if (audio->pcm == nullptr || audio->block_align == 0) {
    return 0;
  }
  const AlsaApi& alsa = Alsa();
  const size_t frames = size / audio->block_align;
  size_t written = 0;
  while (written < frames) {
    const long rc = alsa.writei(
        audio->pcm,
        data + written * audio->block_align,
        static_cast<unsigned long>(frames - written));
    if (rc < 0) {
      if (alsa.recover(audio->pcm, static_cast<int>(rc), 1) < 0) {
        break;
      }
      continue;
    }
    if (rc == 0) {
      break;
    }
    written += static_cast<size_t>(rc);
  }
  // Returning 0 keeps the server's latency estimate optimistic; ALSA buffers
  // the tail and drains it on close.
  return 0;
}

void AudioStart(rdpsndDevicePlugin* device) { (void)device; }

void AudioClose(rdpsndDevicePlugin* device) {
  if (device == nullptr) {
    return;
  }
  MedlinkAudioDevice* audio = Device(device);
  const AlsaApi& alsa = Alsa();
  if (audio->pcm != nullptr && alsa.valid()) {
    alsa.drain(audio->pcm);
    alsa.close(audio->pcm);
  }
  audio->pcm = nullptr;
}

void AudioFree(rdpsndDevicePlugin* device) {
  if (device == nullptr) {
    return;
  }
  AudioClose(device);
  free(Device(device));
}

BOOL AudioDefaultFormat(rdpsndDevicePlugin* device, const AUDIO_FORMAT* desired,
                        AUDIO_FORMAT* default_format) {
  (void)device;
  if (desired == nullptr || default_format == nullptr) {
    return FALSE;
  }
  *default_format = *desired;
  default_format->wFormatTag = WAVE_FORMAT_PCM;
  default_format->wBitsPerSample = 16;
  default_format->nChannels =
      static_cast<UINT16>(std::clamp<int>(default_format->nChannels, 1, 2));
  default_format->nBlockAlign = static_cast<UINT16>(default_format->nChannels * 2);
  default_format->nAvgBytesPerSec =
      default_format->nSamplesPerSec * default_format->nBlockAlign;
  default_format->cbSize = 0;
  default_format->data = nullptr;
  return TRUE;
}

UINT AudioServerFormatAnnounce(rdpsndDevicePlugin* device,
                               const AUDIO_FORMAT* formats, size_t count) {
  (void)device;
  (void)formats;
  (void)count;
  return CHANNEL_RC_OK;
}

UINT MedlinkRdpsndEntry(PFREERDP_RDPSND_DEVICE_ENTRY_POINTS entry_points) {
  if (entry_points == nullptr || entry_points->pRegisterRdpsndDevice == nullptr) {
    return CHANNEL_RC_INITIALIZATION_ERROR;
  }
  auto* device = static_cast<MedlinkAudioDevice*>(
      calloc(1, sizeof(MedlinkAudioDevice)));
  if (device == nullptr) {
    return CHANNEL_RC_NO_MEMORY;
  }
  device->plugin.FormatSupported = AudioFormatSupported;
  device->plugin.Open = AudioOpen;
  device->plugin.GetVolume = AudioGetVolume;
  device->plugin.SetVolume = AudioSetVolume;
  device->plugin.Play = AudioPlay;
  device->plugin.Start = AudioStart;
  device->plugin.Close = AudioClose;
  device->plugin.Free = AudioFree;
  device->plugin.DefaultFormat = AudioDefaultFormat;
  device->plugin.ServerFormatAnnounce = AudioServerFormatAnnounce;
  device->plugin.PlayEx = nullptr;
  entry_points->pRegisterRdpsndDevice(entry_points->rdpsnd, &device->plugin);
  return CHANNEL_RC_OK;
}

FREERDP_LOAD_CHANNEL_ADDIN_ENTRY_FN g_previous_provider = nullptr;

PVIRTUALCHANNELENTRY AudioAddinProvider(LPCSTR name, LPCSTR subsystem,
                                        LPCSTR type, DWORD flags) {
  if (name != nullptr && subsystem != nullptr &&
      strcmp(name, RDPSND_CHANNEL_NAME) == 0 &&
      strcmp(subsystem, "medlink") == 0) {
    return reinterpret_cast<PVIRTUALCHANNELENTRY>(MedlinkRdpsndEntry);
  }
  if (g_previous_provider != nullptr) {
    return g_previous_provider(name, subsystem, type, flags);
  }
  return nullptr;
}

}  // namespace

void RegisterAudioBackend() {
  static std::once_flag once;
  std::call_once(once, [] {
    // Register FreeRDP's built-in static channel addin provider once before
    // chaining the audio provider on top, so subsequent reconnects never
    // overwrite AudioAddinProvider.
    freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0);
    g_previous_provider = freerdp_get_current_addin_provider();
    freerdp_register_addin_provider(AudioAddinProvider, 0);
  });
}

}  // namespace medlink

#else  // MEDLINK_HAVE_FREERDP

namespace medlink {

void RegisterAudioBackend() {}

}  // namespace medlink

#endif  // MEDLINK_HAVE_FREERDP
