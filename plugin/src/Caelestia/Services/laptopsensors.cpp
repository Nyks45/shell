#include "laptopsensors.hpp"

#include <cmath>
#include <optional>

#include <qdir.h>
#include <qfile.h>
#include <qfuturewatcher.h>
#include <qtconcurrentrun.h>

using namespace Qt::StringLiterals;

namespace caelestia::shell::services {

namespace {

std::optional<QString> text(const QString& path) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly | QIODevice::Unbuffered))
        return std::nullopt;
    const auto data = file.read(4096);
    // (a sensor that is asleep or gone opens but gives an error)
    if (data.isEmpty() && file.error() != QFileDevice::NoError)
        return std::nullopt;
    return QString::fromUtf8(data).trimmed();
}

std::optional<double> number(const QString& path) {
    const auto t = text(path);
    if (!t)
        return std::nullopt;
    bool ok = false;
    const double value = t->toDouble(&ok);
    return ok ? std::optional(value) : std::nullopt;
}

// The folders in `dir` whose names match, in order
QStringList folders(const QString& dir, const QString& pattern) {
    QStringList out;
    const QDir d(dir);
    for (const auto& name : d.entryList({ pattern }, QDir::Dirs | QDir::NoDotAndDotDot | QDir::System, QDir::Name))
        out << d.filePath(name);
    return out;
}

void put(QVariantMap& map, const QString& key, const std::optional<double>& value) {
    if (value)
        map.insert(key, *value);
}

} // namespace

LaptopSensors::LaptopSensors(QObject* parent)
    : QObject(parent) {}

void LaptopSensors::read() {
    if (m_reading)
        return;
    m_reading = true;
    auto* watcher = new QFutureWatcher<QVariantMap>(this);
    connect(watcher, &QFutureWatcher<QVariantMap>::finished, this, [this, watcher] {
        m_reading = false;
        watcher->deleteLater();
        emit readings(watcher->result());
    });
    watcher->setFuture(QtConcurrent::run([] {
        return collect();
    }));
}

QVariantMap LaptopSensors::collect(const QString& root) {
    QVariantMap out;

    const QString keyboard = root + u"/class/leds/asus::kbd_backlight"_s;
    put(out, u"kbd"_s, number(keyboard + u"/brightness"_s));
    put(out, u"kbdMax"_s, number(keyboard + u"/max_brightness"_s));

    QVariantList fans;
    for (const auto& hwmon : folders(root + u"/class/hwmon"_s, u"hwmon*"_s)) {
        const auto name = text(hwmon + u"/name"_s).value_or(QString());
        if (name == "asus"_L1) {
            const QDir dir(hwmon);
            for (const auto& file : dir.entryList({ u"fan*_input"_s }, QDir::Files | QDir::System, QDir::Name)) {
                const auto rpm = number(dir.filePath(file));
                if (!rpm)
                    continue;
                const QString id = file.chopped(6); // (without "_input")
                fans << QVariantMap { { u"label"_s, text(dir.filePath(id + u"_label"_s)).value_or(id) }, { u"rpm"_s, *rpm } };
            }
        } else if (name == "coretemp"_L1) {
            put(out, u"cpuTemp"_s, number(hwmon + u"/temp1_input"_s));
        } else if (name == "lnl_pmt"_L1) {
            put(out, u"gpuTemp"_s, number(hwmon + u"/temp1_input"_s));
            put(out, u"npuTemp"_s, number(hwmon + u"/temp3_input"_s));
        }
    }
    out.insert(u"fans"_s, fans);

    const QString supplies = root + u"/class/power_supply"_s;
    if (const auto batteries = folders(supplies, u"BAT*"_s); !batteries.isEmpty()) {
        const auto& b = batteries.first();
        put(out, u"energyFull"_s, number(b + u"/energy_full"_s));
        put(out, u"energyDesign"_s, number(b + u"/energy_full_design"_s));
        put(out, u"energyNow"_s, number(b + u"/energy_now"_s));
        put(out, u"powerNow"_s, number(b + u"/power_now"_s));
        put(out, u"cycles"_s, number(b + u"/cycle_count"_s));
        put(out, u"chargeLimit"_s, number(b + u"/charge_control_end_threshold"_s));
        out.insert(u"batteryStatus"_s, text(b + u"/status"_s).value_or(QString()));
    }
    for (const auto& ac : folders(supplies, u"AC*"_s)) {
        if (const auto online = number(ac + u"/online"_s))
            out.insert(u"ac"_s, *online > 0);
    }
    double watts = 0;
    for (const auto& source : folders(supplies, u"ucsi-source-psy-*"_s)) {
        if (number(source + u"/online"_s).value_or(0) < 1)
            continue;
        const auto volts = number(source + u"/voltage_now"_s);
        auto amps = number(source + u"/current_now"_s);
        if (!amps)
            amps = number(source + u"/current_max"_s);
        if (volts && amps)
            watts = std::floor(*volts * *amps / 1e12);
    }
    out.insert(u"chargerWatts"_s, watts);

    // The webcam (3277:0059) is on when it's let onto the bus, and with it one of its video interfaces
    for (const auto& device : folders(root + u"/bus/usb/devices"_s, u"*"_s)) {
        if (text(device + u"/idVendor"_s) != "3277"_L1 || text(device + u"/idProduct"_s) != "0059"_L1)
            continue;
        bool on = false;
        if (text(device + u"/authorized"_s) == "1"_L1) {
            const auto id = device.section(u'/', -1);
            for (const auto& part : folders(device, id + u":1.*"_s))
                on = on || (text(part + u"/bInterfaceClass"_s) == "0e"_L1 && text(part + u"/authorized"_s) == "1"_L1);
        }
        out.insert(u"camera"_s, on);
    }

    for (const auto& device : folders(root + u"/bus/iio/devices"_s, u"iio:device*"_s)) {
        if (text(device + u"/name"_s) != "als"_L1)
            continue;
        auto raw = number(device + u"/in_illuminance_raw"_s);
        if (!raw)
            raw = number(device + u"/in_intensity_both_raw"_s);
        out.insert(u"lux"_s, raw ? *raw * number(device + u"/in_illuminance_scale"_s).value_or(1) : -1);
    }
    return out;
}

} // namespace caelestia::shell::services
