#include "audio_capture.h"

#include <dlfcn.h>
#include <glib.h>

#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

// Định nghĩa tối giản tương thích ABI của <pulse/simple.h> để dlopen
// libpulse-simple.so.0 mà không ràng buộc cứng lúc biên dịch/đóng gói.
struct PaSampleSpec {
  int format;
  uint32_t rate;
  uint8_t channels;
};

struct PaBufferAttr {
  uint32_t maxlength;
  uint32_t tlength;
  uint32_t prebuf;
  uint32_t minreq;
  uint32_t fragsize;
};

constexpr int kPaSampleS16Le = 3;
constexpr int kPaStreamRecord = 2;

struct PaSimple;

using PaSimpleNewFn = PaSimple* (*)(const char* server,
                                    const char* name,
                                    int dir,
                                    const char* dev,
                                    const char* stream_name,
                                    const PaSampleSpec* ss,
                                    const void* map,
                                    const PaBufferAttr* attr,
                                    int* error);
using PaSimpleReadFn = int (*)(PaSimple* s,
                               void* data,
                               size_t bytes,
                               int* error);
using PaSimpleFreeFn = void (*)(PaSimple* s);
using PaStrerrorFn = const char* (*)(int error);

struct PulseLib {
  void* simple_handle = nullptr;
  void* pulse_handle = nullptr;
  PaSimpleNewFn pa_simple_new = nullptr;
  PaSimpleReadFn pa_simple_read = nullptr;
  PaSimpleFreeFn pa_simple_free = nullptr;
  PaStrerrorFn pa_strerror = nullptr;

  bool load() {
    if (pa_simple_new != nullptr) {
      return true;
    }
    simple_handle = dlopen("libpulse-simple.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (simple_handle == nullptr) {
      simple_handle = dlopen("libpulse-simple.so", RTLD_LAZY | RTLD_LOCAL);
    }
    if (simple_handle == nullptr) {
      return false;
    }
    pa_simple_new =
        reinterpret_cast<PaSimpleNewFn>(dlsym(simple_handle, "pa_simple_new"));
    pa_simple_read = reinterpret_cast<PaSimpleReadFn>(
        dlsym(simple_handle, "pa_simple_read"));
    pa_simple_free = reinterpret_cast<PaSimpleFreeFn>(
        dlsym(simple_handle, "pa_simple_free"));

    pulse_handle = dlopen("libpulse.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (pulse_handle != nullptr) {
      pa_strerror =
          reinterpret_cast<PaStrerrorFn>(dlsym(pulse_handle, "pa_strerror"));
    }

    if (pa_simple_new == nullptr || pa_simple_read == nullptr ||
        pa_simple_free == nullptr) {
      dlclose(simple_handle);
      simple_handle = nullptr;
      pa_simple_new = nullptr;
      pa_simple_read = nullptr;
      pa_simple_free = nullptr;
      return false;
    }
    return true;
  }

  std::string format_error(int err) const {
    if (pa_strerror != nullptr) {
      const char* s = pa_strerror(err);
      if (s != nullptr && s[0] != '\0') {
        return std::string(s);
      }
    }
    return "PulseAudio error " + std::to_string(err);
  }
};

struct AudioCaptureState {
  PulseLib pulse;
  std::mutex channel_mu;
  FlMethodChannel* method_channel = nullptr;
  FlEventChannel* event_channel = nullptr;
  bool stream_listening = false;
  bool alive = true;

  std::mutex capture_mu;
  std::atomic<bool> running{false};
  std::thread worker;
};

AudioCaptureState* g_state = nullptr;

struct ChunkDispatch {
  AudioCaptureState* state;
  std::vector<uint8_t> bytes;
};

struct ErrorDispatch {
  AudioCaptureState* state;
  std::string message;
};

gboolean dispatch_chunk_on_main(gpointer user_data) {
  std::unique_ptr<ChunkDispatch> item(static_cast<ChunkDispatch*>(user_data));
  AudioCaptureState* st = item->state;
  std::lock_guard<std::mutex> lock(st->channel_mu);
  if (!st->alive || !st->stream_listening || st->event_channel == nullptr) {
    return G_SOURCE_REMOVE;
  }
  g_autoptr(FlValue) payload =
      fl_value_new_uint8_list(item->bytes.data(), item->bytes.size());
  fl_event_channel_send(st->event_channel, payload, nullptr, nullptr);
  return G_SOURCE_REMOVE;
}

gboolean dispatch_error_on_main(gpointer user_data) {
  std::unique_ptr<ErrorDispatch> item(static_cast<ErrorDispatch*>(user_data));
  AudioCaptureState* st = item->state;
  std::lock_guard<std::mutex> lock(st->channel_mu);
  if (!st->alive || !st->stream_listening || st->event_channel == nullptr) {
    return G_SOURCE_REMOVE;
  }
  fl_event_channel_send_error(st->event_channel, "CAPTURE_ERROR",
                              item->message.c_str(), nullptr, nullptr, nullptr);
  return G_SOURCE_REMOVE;
}

void stop_capture_locked(AudioCaptureState* st) {
  st->running.store(false);
  if (st->worker.joinable()) {
    st->worker.join();
  }
}

void start_capture_method(AudioCaptureState* st,
                          FlMethodCall* method_call,
                          FlValue* args) {
  uint32_t sample_rate = 16000;
  uint8_t channels = 1;
  if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* sr_val = fl_value_lookup_string(args, "sampleRate");
    if (sr_val != nullptr && fl_value_get_type(sr_val) == FL_VALUE_TYPE_INT) {
      int64_t sr = fl_value_get_int(sr_val);
      if (sr >= 8000 && sr <= 48000) {
        sample_rate = static_cast<uint32_t>(sr);
      }
    }
    FlValue* ch_val = fl_value_lookup_string(args, "channels");
    if (ch_val != nullptr && fl_value_get_type(ch_val) == FL_VALUE_TYPE_INT) {
      int64_t ch = fl_value_get_int(ch_val);
      if (ch == 1 || ch == 2) {
        channels = static_cast<uint8_t>(ch);
      }
    }
  }

  std::lock_guard<std::mutex> cap_lock(st->capture_mu);
  stop_capture_locked(st);

  if (!st->pulse.load()) {
    g_autoptr(FlValue) res = fl_value_new_map();
    fl_value_set_string_take(res, "ok", fl_value_new_bool(FALSE));
    fl_value_set_string_take(
        res, "error",
        fl_value_new_string(
            "Không tìm thấy thư viện âm thanh libpulse-simple trên hệ thống."));
    fl_method_call_respond_success(method_call, res, nullptr);
    return;
  }

  PaSampleSpec ss{};
  ss.format = kPaSampleS16Le;
  ss.rate = sample_rate;
  ss.channels = channels;

  // Khung 80 ms: đủ nhỏ để TinyASR stream mượt và thoát nhanh khi bấm Dừng.
  const size_t chunk_bytes =
      static_cast<size_t>(sample_rate / 1000) * 80 * channels * 2;
  PaBufferAttr attr{};
  attr.maxlength = static_cast<uint32_t>(-1);
  attr.tlength = static_cast<uint32_t>(-1);
  attr.prebuf = static_cast<uint32_t>(-1);
  attr.minreq = static_cast<uint32_t>(-1);
  attr.fragsize = static_cast<uint32_t>(chunk_bytes);

  int pa_err = 0;
  PaSimple* handle = st->pulse.pa_simple_new(
      nullptr, "Mướp Agents", kPaStreamRecord, nullptr, "Voice Input", &ss,
      nullptr, &attr, &pa_err);
  if (handle == nullptr) {
    std::string msg = "Không mở được micro: " + st->pulse.format_error(pa_err);
    g_autoptr(FlValue) res = fl_value_new_map();
    fl_value_set_string_take(res, "ok", fl_value_new_bool(FALSE));
    fl_value_set_string_take(res, "error", fl_value_new_string(msg.c_str()));
    fl_method_call_respond_success(method_call, res, nullptr);
    return;
  }

  st->running.store(true);
  st->worker = std::thread([st, handle, chunk_bytes]() {
    std::vector<uint8_t> buf(chunk_bytes);
    while (st->running.load()) {
      int read_err = 0;
      int rc = st->pulse.pa_simple_read(handle, buf.data(), buf.size(),
                                        &read_err);
      if (rc < 0) {
        if (st->running.load()) {
          auto* err = new ErrorDispatch{
              st, "Lỗi đọc dữ liệu từ micro: " +
                      st->pulse.format_error(read_err)};
          g_idle_add(dispatch_error_on_main, err);
        }
        break;
      }
      if (!st->running.load()) {
        break;
      }
      auto* chunk = new ChunkDispatch{st, buf};
      g_idle_add(dispatch_chunk_on_main, chunk);
    }
    st->pulse.pa_simple_free(handle);
  });

  g_autoptr(FlValue) res = fl_value_new_map();
  fl_value_set_string_take(res, "ok", fl_value_new_bool(TRUE));
  fl_method_call_respond_success(method_call, res, nullptr);
}

void method_call_cb(FlMethodChannel* /*channel*/,
                    FlMethodCall* method_call,
                    gpointer user_data) {
  auto* st = static_cast<AudioCaptureState*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (std::strcmp(method, "isAvailable") == 0) {
    bool ok = st->pulse.load();
    g_autoptr(FlValue) val = fl_value_new_bool(ok ? TRUE : FALSE);
    fl_method_call_respond_success(method_call, val, nullptr);
    return;
  }
  if (std::strcmp(method, "start") == 0) {
    start_capture_method(st, method_call, args);
    return;
  }
  if (std::strcmp(method, "stop") == 0) {
    {
      std::lock_guard<std::mutex> cap_lock(st->capture_mu);
      stop_capture_locked(st);
    }
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    fl_method_call_respond_success(method_call, val, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

FlMethodErrorResponse* stream_listen_cb(FlEventChannel* /*channel*/,
                                        FlValue* /*args*/,
                                        gpointer user_data) {
  auto* st = static_cast<AudioCaptureState*>(user_data);
  std::lock_guard<std::mutex> lock(st->channel_mu);
  st->stream_listening = true;
  return nullptr;
}

FlMethodErrorResponse* stream_cancel_cb(FlEventChannel* /*channel*/,
                                        FlValue* /*args*/,
                                        gpointer user_data) {
  auto* st = static_cast<AudioCaptureState*>(user_data);
  {
    std::lock_guard<std::mutex> lock(st->channel_mu);
    st->stream_listening = false;
  }
  std::lock_guard<std::mutex> cap_lock(st->capture_mu);
  stop_capture_locked(st);
  return nullptr;
}

}  // namespace

void register_audio_capture_channels(FlView* view) {
  if (g_state != nullptr) {
    dispose_audio_capture_channels();
  }
  auto* st = new AudioCaptureState();
  g_state = st;

  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

  st->method_channel = fl_method_channel_new(
      messenger, "vn.muop.agents/audio_capture", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(st->method_channel, method_call_cb,
                                            st, nullptr);

  st->event_channel = fl_event_channel_new(
      messenger, "vn.muop.agents/audio_capture/stream", FL_METHOD_CODEC(codec));
  fl_event_channel_set_stream_handlers(st->event_channel, stream_listen_cb,
                                       stream_cancel_cb, st, nullptr);
}

void dispose_audio_capture_channels() {
  AudioCaptureState* st = g_state;
  if (st == nullptr) {
    return;
  }
  g_state = nullptr;
  {
    std::lock_guard<std::mutex> lock(st->channel_mu);
    st->alive = false;
    st->stream_listening = false;
  }
  {
    std::lock_guard<std::mutex> cap_lock(st->capture_mu);
    stop_capture_locked(st);
  }
  g_clear_object(&st->method_channel);
  g_clear_object(&st->event_channel);
  if (st->pulse.simple_handle != nullptr) {
    dlclose(st->pulse.simple_handle);
  }
  if (st->pulse.pulse_handle != nullptr) {
    dlclose(st->pulse.pulse_handle);
  }
  delete st;
}
