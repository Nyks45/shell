#include "cavaprovider.hpp"

#include <qloggingcategory.h>

#include <cava/cavacore.h>

#include <cmath>
#include <cstddef>

#include "audiocollector.hpp"
#include "audioprovider.hpp"

namespace {

Q_LOGGING_CATEGORY(lcCava, "caelestia.services.cava", QtInfoMsg)
Q_LOGGING_CATEGORY(lcCavaProcessor, "caelestia.services.cava.processor", QtInfoMsg)

} // namespace

namespace caelestia::shell::services {

CavaProcessor::CavaProcessor(QObject* parent)
    : AudioProcessor(parent)
    , m_plan(nullptr)
    , m_in(new double[ac::k_chunkSize])
    , m_out(nullptr)
    , m_bars(0) {};

CavaProcessor::~CavaProcessor() {
    cleanup();
    delete[] m_in;
}

void CavaProcessor::process() {
    if (!m_plan || m_bars == 0 || !m_out) {
        return;
    }

    auto& collector = AudioCollector::instance();
    if (!collector.isStreaming() && m_allZero) {
        return;
    }

    const int count = static_cast<int>(collector.readChunk(m_in));

    // Process in data via cava
    cava_execute(m_in, count, m_out, m_plan);

    // Apply monstercat filter reusing scratch buffer
    if (m_workValues.size() != m_bars) {
        m_workValues.resize(m_bars);
    }

    // Left to right pass
    const double inv = 1.0 / 1.5;
    double carry = 0.0;
    for (int i = 0; i < m_bars; ++i) {
        carry = std::max(m_out[i], carry * inv);
        m_workValues[i] = carry;
    }

    // Right to left pass and combine
    constexpr double k_eps = 0.002;
    bool allZero = true;
    bool changed = m_values.size() != m_bars;
    carry = 0.0;
    for (int i = m_bars - 1; i >= 0; --i) {
        carry = std::max(m_out[i], carry * inv);
        const double v = std::max(m_workValues[i], carry);
        m_workValues[i] = v;
        if (v > k_eps) {
            allZero = false;
        }
        if (!changed && std::abs(v - m_values[i]) > k_eps) {
            changed = true;
        }
    }

    m_allZero = allZero;
    if (changed) {
        if (m_values.size() != m_bars) {
            m_values.resize(m_bars);
        }
        std::copy(m_workValues.cbegin(), m_workValues.cend(), m_values.begin());
        emit valuesChanged(m_values);
    }
}

void CavaProcessor::setBars(int bars) {
    if (bars < 0) {
        qCWarning(lcCavaProcessor) << "setBars: bars must be greater than 0. Setting to 0.";
        bars = 0;
    }

    if (m_bars != bars) {
        m_bars = bars;
        m_allZero = true;
        reload();
    }
}

void CavaProcessor::reload() {
    cleanup();
    initCava();
}

void CavaProcessor::cleanup() {
    if (m_plan) {
        cava_destroy(m_plan);
        m_plan = nullptr;
    }

    if (m_out) {
        delete[] m_out;
        m_out = nullptr;
    }
}

void CavaProcessor::initCava() {
    if (m_plan || m_bars == 0) {
        return;
    }

    m_plan = cava_init(m_bars, ac::k_sampleRate, 1, 1, 0.85, 50, 10000);
    m_out = new double[static_cast<size_t>(m_bars)];
}

CavaProvider::CavaProvider(QObject* parent)
    : AudioProvider(parent)
    , m_bars(0)
    , m_values(m_bars, 0.0) {
    m_processor = new CavaProcessor();

    connect(static_cast<CavaProcessor*>(m_processor), &CavaProcessor::valuesChanged, this, &CavaProvider::updateValues);
}

void CavaProvider::start() {
    const bool lazyInit = !hasThread();
    AudioProvider::start();
    if (lazyInit && m_bars > 0) {
        QMetaObject::invokeMethod(
            static_cast<CavaProcessor*>(m_processor), &CavaProcessor::setBars, Qt::QueuedConnection, m_bars);
    }
}

int CavaProvider::bars() const {
    return m_bars;
}

void CavaProvider::setBars(int bars) {
    if (bars < 0) {
        qCWarning(lcCava) << "setBars: bars must be greater than 0. Setting to 0.";
        bars = 0;
    }

    if (m_bars == bars) {
        return;
    }

    m_values.resize(bars, 0.0);
    m_bars = bars;
    emit barsChanged();
    emit valuesChanged();

    if (hasThread()) {
        QMetaObject::invokeMethod(
            static_cast<CavaProcessor*>(m_processor), &CavaProcessor::setBars, Qt::QueuedConnection, bars);
    }
}

QVector<double> CavaProvider::values() const {
    return m_values;
}

void CavaProvider::updateValues(const QVector<double>& values) {
    constexpr double k_eps = 0.002;
    bool changed = values.size() != m_values.size();
    if (!changed) {
        for (qsizetype i = 0; i < values.size(); ++i) {
            if (std::abs(values[i] - m_values[i]) > k_eps) {
                changed = true;
                break;
            }
        }
    }
    if (changed) {
        m_values = values;
        emit valuesChanged();
    }
}

} // namespace caelestia::shell::services
