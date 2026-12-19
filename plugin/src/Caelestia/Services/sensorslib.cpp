#include "sensorslib.hpp"

#include <qloggingcategory.h>

#include <sensors/sensors.h>

#include <atomic>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <utility>
#include <vector>

namespace {

Q_LOGGING_CATEGORY(lcSensorsLib, "caelestia.services.sensorslib", QtInfoMsg)

} // namespace

namespace caelestia::shell::services::sensorslib {

namespace {

struct SensorHandle {
    const sensors_chip_name* chip = nullptr;
    int subfeature = 0;
};

std::atomic<bool> g_initOk{ false };
std::once_flag g_initFlag;
std::vector<SensorHandle> g_cpuPrimary;
std::vector<SensorHandle> g_cpuFallback;
std::vector<SensorHandle> g_gpuPrimary;
std::vector<SensorHandle> g_gpuFallback;

[[nodiscard]] QByteArray featureLabel(const sensors_chip_name* chip, const sensors_feature* feat) {
    char* raw = sensors_get_label(chip, feat);
    if (!raw)
        return {};
    QByteArray out(raw);
    std::free(raw);
    return out;
}

bool labelEquals(const QByteArray& label, const char* literal) {
    return label == QByteArrayView(literal);
}

bool labelStartsWith(const QByteArray& label, const char* prefix) {
    const auto n = std::strlen(prefix);
    return std::cmp_greater_equal(label.size(), n) && std::memcmp(label.constData(), prefix, n) == 0;
}

enum class GpuTempKind : std::uint8_t {
    None,
    Primary,
    Fallback,
};

// Indexed tempN labels and the vendor die labels are the reading we want,
// junction/mem only stand in when no primary sensor exists
GpuTempKind classifyGpuTempLabel(const QByteArray& label) {
    if (label.isEmpty())
        return GpuTempKind::None;

    const auto tempIndexed =
        labelStartsWith(label, "temp") && label.size() > 4 && std::isdigit(static_cast<unsigned char>(label[4]));
    if (tempIndexed || labelEquals(label, "GPU core") || labelEquals(label, "edge"))
        return GpuTempKind::Primary;
    if (labelEquals(label, "junction") || labelEquals(label, "mem"))
        return GpuTempKind::Fallback;

    return GpuTempKind::None;
}

void doInit() {
    if (sensors_init(nullptr) != 0) {
        qCWarning(lcSensorsLib, "sensors_init failed");
        g_initOk.store(false, std::memory_order_release);
        return;
    }

    // Cache matching chip/subfeature handles once: libsensors topology is static per process.
    int chipNr = 0;
    while (const auto* chip = sensors_get_detected_chips(nullptr, &chipNr)) {
        int featNr = 0;
        while (const auto* feat = sensors_get_features(chip, &featNr)) {
            if (feat->type != SENSORS_FEATURE_TEMP)
                continue;
            const auto* sf = sensors_get_subfeature(chip, feat, SENSORS_SUBFEATURE_TEMP_INPUT);
            if (!sf)
                continue;
            const auto label = featureLabel(chip, feat);
            if (label.isEmpty())
                continue;
            const SensorHandle handle{ chip, sf->number };

            if (labelStartsWith(label, "Package id ") || labelEquals(label, "Tdie"))
                g_cpuPrimary.push_back(handle);
            else if (labelEquals(label, "Tctl"))
                g_cpuFallback.push_back(handle);

            if (chip->bus.type == SENSORS_BUS_TYPE_PCI) {
                const auto kind = classifyGpuTempLabel(label);
                if (kind == GpuTempKind::Primary)
                    g_gpuPrimary.push_back(handle);
                else if (kind == GpuTempKind::Fallback)
                    g_gpuFallback.push_back(handle);
            }
        }
    }

    g_initOk.store(true, std::memory_order_release);
    std::atexit([] {
        if (g_initOk.load(std::memory_order_acquire)) {
            g_cpuPrimary.clear();
            g_cpuFallback.clear();
            g_gpuPrimary.clear();
            g_gpuFallback.clear();
            sensors_cleanup();
        }
    });
}

[[nodiscard]] std::optional<double> readHandle(const SensorHandle& h) {
    double value = 0.0;
    if (sensors_get_value(h.chip, h.subfeature, &value) != 0)
        return std::nullopt;
    return value;
}

[[nodiscard]] std::optional<double> averageHandles(const std::vector<SensorHandle>& handles) {
    double sum = 0.0;
    int count = 0;
    for (const auto& h : handles) {
        if (const auto v = readHandle(h)) {
            sum += *v;
            ++count;
        }
    }
    if (count == 0)
        return std::nullopt;
    return sum / count;
}

} // namespace

void ensureInit() {
    std::call_once(g_initFlag, doInit);
}

std::optional<double> cpuPackageTemp() {
    ensureInit();
    if (!g_initOk.load(std::memory_order_acquire))
        return std::nullopt;

    std::optional<double> last;
    for (const auto& h : g_cpuPrimary) {
        if (const auto v = readHandle(h))
            last = v;
    }
    if (last.has_value())
        return last;

    for (const auto& h : g_cpuFallback) {
        if (const auto v = readHandle(h))
            last = v;
    }
    return last;
}

std::optional<double> gpuPciAverageTemp() {
    ensureInit();
    if (!g_initOk.load(std::memory_order_acquire))
        return std::nullopt;

    if (const auto avg = averageHandles(g_gpuPrimary))
        return avg;
    return averageHandles(g_gpuFallback);
}

} // namespace caelestia::shell::services::sensorslib
