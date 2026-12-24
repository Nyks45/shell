#include "audiocollector.hpp"

#include <qloggingcategory.h>
#include <qtimer.h>

#include <pipewire/pipewire.h>

#include <algorithm>
#include <mutex>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include "service.hpp"

namespace {

Q_LOGGING_CATEGORY(lcAcWorker, "caelestia.services.ac.worker", QtInfoMsg)

} // namespace

namespace caelestia::shell::services {

PipeWireWorker::PipeWireWorker(std::stop_token token, AudioCollector* collector)
    : m_loop(nullptr)
    , m_stream(nullptr)
    , m_stopEvent(nullptr)
    , m_token(std::move(token))
    , m_collector(collector) {
    pw_init(nullptr, nullptr);

    m_loop = pw_main_loop_new(nullptr);
    if (!m_loop) {
        qCWarning(lcAcWorker) << "init: failed to create PipeWire main loop";
        pw_deinit();
        return;
    }

    pw_loop* loop = pw_main_loop_get_loop(m_loop);
    m_stopEvent = pw_loop_add_event(loop, handleStop, this);
    if (!m_stopEvent) {
        qCWarning(lcAcWorker) << "init: failed to create stop event";
        pw_main_loop_destroy(m_loop);
        m_loop = nullptr;
        pw_deinit();
        return;
    }

    auto* props = pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Music", nullptr);
    pw_properties_set(props, PW_KEY_STREAM_CAPTURE_SINK, "true");
    pw_properties_set(props, PW_KEY_NODE_PASSIVE, "true");
    pw_properties_set(props, PW_KEY_NODE_VIRTUAL, "true");
    pw_properties_set(props, PW_KEY_STREAM_DONT_REMIX, "false");
    pw_properties_set(props, "channelmix.upmix", "true");

    std::vector<uint8_t> buffer(ac::k_chunkSize);
    spa_pod_builder b;
    spa_pod_builder_init(&b, buffer.data(), static_cast<quint32>(buffer.size()));

    spa_audio_info_raw info{};
    info.format = SPA_AUDIO_FORMAT_S16;
    info.rate = ac::k_sampleRate;
    info.channels = 1;

    const spa_pod* params[1];
    params[0] = spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat, &info);

    pw_stream_events events{};
    events.version = PW_VERSION_STREAM_EVENTS;
    events.state_changed = [](void* data, pw_stream_state, pw_stream_state state, const char*) {
        auto* self = static_cast<PipeWireWorker*>(data);
        self->streamStateChanged(state);
    };
    events.process = [](void* data) {
        auto* self = static_cast<PipeWireWorker*>(data);
        self->processStream();
    };

    m_stream = pw_stream_new_simple(loop, "caelestia-shell", props, &events, this);
    if (!m_stream) {
        qCWarning(lcAcWorker) << "init: failed to create stream";
        pw_loop_destroy_source(loop, m_stopEvent);
        m_stopEvent = nullptr;
        pw_main_loop_destroy(m_loop);
        m_loop = nullptr;
        pw_deinit();
        return;
    }

    const auto flags = static_cast<pw_stream_flags>(static_cast<quint32>(PW_STREAM_FLAG_AUTOCONNECT) |
                                                    static_cast<quint32>(PW_STREAM_FLAG_MAP_BUFFERS) |
                                                    static_cast<quint32>(PW_STREAM_FLAG_RT_PROCESS));
    const int success = pw_stream_connect(m_stream, PW_DIRECTION_INPUT, PW_ID_ANY, flags, params, 1);
    if (success < 0) {
        qCWarning(lcAcWorker) << "init: failed to connect stream";
        pw_stream_destroy(m_stream);
        pw_loop_destroy_source(loop, m_stopEvent);
        m_stopEvent = nullptr;
        pw_main_loop_destroy(m_loop);
        m_loop = nullptr;
        pw_deinit();
        return;
    }

    m_collector->registerLoop(m_loop, m_stopEvent);
    if (!m_token.stop_requested()) {
        pw_main_loop_run(m_loop);
    }
    m_collector->unregisterLoop();
    m_collector->setStreaming(false);

    pw_stream_destroy(m_stream);
    pw_loop_destroy_source(loop, m_stopEvent);
    m_stopEvent = nullptr;
    pw_main_loop_destroy(m_loop);
    m_loop = nullptr;
    pw_deinit();
}

void PipeWireWorker::handleStop(void* data, uint64_t) {
    auto* self = static_cast<PipeWireWorker*>(data);
    if (self->m_token.stop_requested()) {
        pw_main_loop_quit(self->m_loop);
    }
}

void PipeWireWorker::streamStateChanged(pw_stream_state state) {
    switch (state) {
    case PW_STREAM_STATE_STREAMING:
        m_collector->setStreaming(true);
        break;
    case PW_STREAM_STATE_PAUSED:
        m_collector->setStreaming(false);
        m_collector->clearBuffer();
        break;
    case PW_STREAM_STATE_UNCONNECTED:
    case PW_STREAM_STATE_ERROR:
        m_collector->setStreaming(false);
        m_collector->clearBuffer();
        pw_main_loop_quit(m_loop);
        break;
    default:
        break;
    }
}

void PipeWireWorker::processStream() {
    if (m_token.stop_requested()) {
        pw_main_loop_quit(m_loop);
        return;
    }

    pw_buffer* const buffer = pw_stream_dequeue_buffer(m_stream);
    if (buffer == nullptr) {
        return;
    }

    const spa_buffer* buf = buffer->buffer;
    const auto* samples = reinterpret_cast<const qint16*>(buf->datas[0].data);
    if (samples != nullptr) {
        const quint32 count = buf->datas[0].chunk->size / sizeof(qint16);
        m_collector->loadChunk(samples, count);
    }

    pw_stream_queue_buffer(m_stream, buffer);
}

AudioCollector& AudioCollector::instance() {
    static AudioCollector s_instance;
    return s_instance;
}

void AudioCollector::clearBuffer() {
    const std::scoped_lock lock(m_samplesLock);
    m_samples.clear();
    m_discardPending.store(true, std::memory_order_release);
}

void AudioCollector::loadChunk(const qint16* samples, quint32 count) {
    if (m_discardPending.exchange(false, std::memory_order_acquire)) {
        m_pending.clear();
    }

    const auto toFloat = [](qint16 sample) {
        return static_cast<float>(sample) / 32768.0f;
    };

    // Called on the RT thread, so stash the chunk until the next callback rather than wait on a reader
    const std::unique_lock lock(m_samplesLock, std::try_to_lock);
    if (!lock.owns_lock()) {
        m_pending.push(std::span(samples, count), toFloat);
        return;
    }

    m_pending.pushTo(m_samples);
    m_pending.clear();
    m_samples.push(std::span(samples, count), toFloat);
}

template <typename T> quint32 AudioCollector::readLatest(T* out, quint32 count) {
    if (count == 0 || count > ac::k_chunkSize) {
        count = ac::k_chunkSize;
    }

    const std::span dest(out, count);
    const std::scoped_lock lock(m_samplesLock);

    // Pad the front with silence until the window has filled after a clear
    const auto available = static_cast<size_t>(std::min(m_samples.count(), static_cast<qsizetype>(count)));
    std::ranges::fill(dest.first(count - available), T(0));
    m_samples.copyLatest(dest.last(available), [](float sample) {
        return static_cast<T>(sample);
    });

    return count;
}

quint32 AudioCollector::readChunk(float* out, quint32 count) {
    return readLatest(out, count);
}

quint32 AudioCollector::readChunk(double* out, quint32 count) {
    return readLatest(out, count);
}

AudioCollector::AudioCollector(QObject* parent)
    : Service(parent)
    , m_samples(ac::k_chunkSize)
    , m_pending(ac::k_chunkSize)
    , m_discardPending(false) {}

AudioCollector::~AudioCollector() {
    AudioCollector::stop();
}

bool AudioCollector::isStreaming() const {
    return m_streaming.load(std::memory_order_acquire);
}

void AudioCollector::setStreaming(bool streaming) {
    m_streaming.store(streaming, std::memory_order_release);
}

void AudioCollector::registerLoop(pw_main_loop* loop, spa_source* stopEvent) {
    const std::scoped_lock lock(m_loopMutex);
    m_loop = loop;
    m_stopEvent = stopEvent;
}

void AudioCollector::unregisterLoop() {
    const std::scoped_lock lock(m_loopMutex);
    m_loop = nullptr;
    m_stopEvent = nullptr;
}

void AudioCollector::start() {
    if (m_thread.joinable()) {
        return;
    }

    clearBuffer();
    m_wanted = true;

    m_thread = std::jthread([this](std::stop_token token) {
        const auto asked = token;
        const PipeWireWorker worker(std::move(token), this);
        if (!asked.stop_requested())
            QMetaObject::invokeMethod(this, &AudioCollector::workerEnded, Qt::QueuedConnection);
    });
}

void AudioCollector::workerEnded() {
    if (!m_wanted)
        return;
    if (m_thread.joinable())
        m_thread.join();

    // Again after 1, 2, 4, 8 and then every 10 s, for as long as somebody uses it
    const int wait = std::min(10000, 1000 << std::min(m_retries, 4));
    ++m_retries;
    QTimer::singleShot(wait, this, [this] {
        if (m_wanted)
            start();
    });
}

void AudioCollector::stop() {
    m_wanted = false;
    m_retries = 0;
    if (m_thread.joinable()) {
        m_thread.request_stop();
        {
            const std::scoped_lock lock(m_loopMutex);
            if (m_loop && m_stopEvent) {
                pw_loop_signal_event(pw_main_loop_get_loop(m_loop), m_stopEvent);
            }
        }
        m_thread.join();
    }
}

} // namespace caelestia::shell::services
