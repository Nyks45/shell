#include "gpu.hpp"

#include <algorithm>
#include <cstring>
#include <time.h>
#include <unistd.h>

#include <QtConcurrent/QtConcurrent>
#include <qdir.h>
#include <qelapsedtimer.h>
#include <qdiriterator.h>
#include <qfile.h>
#include <qfuturewatcher.h>
#include <qregularexpression.h>
#include <qset.h>

#include "config/rootnodes.hpp"
#include "config/serviceconfig.hpp"
#include "sensorslib.hpp"

namespace caelestia::shell::services {

using Qt::StringLiterals::operator""_s;

namespace {

quint64 monotonicNs() {
    struct timespec ts {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<quint64>(ts.tv_sec) * 1000000000ULL + static_cast<quint64>(ts.tv_nsec);
}

struct DrmEngineSnapshot {
    QHash<QString, QPair<quint64, quint64>> counters;
};

// Per-client DRM fdinfo hardware engine cycle counters across all readable
// processes (each client counted once, matching Processes::scanDrmClients()).
DrmEngineSnapshot scanDrmEngineCounters() {
    DrmEngineSnapshot snap;
    auto& out = snap.counters;
    QSet<QString> seenClients;
    const quint64 now = monotonicNs();
    const QStringList pids = QDir(u"/proc"_s).entryList(QDir::Dirs | QDir::NoDotAndDotDot);
    char link[256];
    for (const QString& entry : pids) {
        bool ok = false;
        entry.toInt(&ok);
        if (!ok) {
            continue;
        }
        const QString fdDir = u"/proc/"_s + entry + u"/fd"_s;
        const QStringList fds = QDir(fdDir).entryList(QDir::Files | QDir::System | QDir::NoDotAndDotDot);
        for (const QString& fd : fds) {
            const QByteArray path = (fdDir + u'/' + fd).toLocal8Bit();
            const ssize_t n = readlink(path.constData(), link, sizeof(link) - 1);
            if (n <= 0 || std::strncmp(link, "/dev/dri/", 9) != 0) {
                continue;
            }
            QFile info(u"/proc/"_s + entry + u"/fdinfo/"_s + fd);
            if (!info.open(QIODevice::ReadOnly | QIODevice::Text)) {
                continue;
            }
            QByteArray driver, pdev, clientId;
            QHash<QByteArray, QPair<quint64, quint64>> engines;
            for (const QByteArray& line : info.readAll().split('\n')) {
                const qsizetype colon = line.indexOf(':');
                if (colon < 0 || !line.startsWith("drm-")) {
                    continue;
                }
                const QByteArray key = line.left(colon);
                const QByteArray val = line.mid(colon + 1).trimmed();
                if (key == "drm-driver") {
                    driver = val;
                } else if (key == "drm-pdev") {
                    pdev = val;
                } else if (key == "drm-client-id") {
                    clientId = val;
                } else if (key.startsWith("drm-cycles-")) {
                    engines[key.mid(11)].first = val.toULongLong();
                } else if (key.startsWith("drm-total-cycles-")) {
                    engines[key.mid(17)].second = val.toULongLong();
                } else if (key.startsWith("drm-engine-") && !key.startsWith("drm-engine-capacity-")) {
                    auto& e = engines[key.mid(11)];
                    e.first = val.split(' ').value(0).toULongLong();
                    e.second = now;
                }
            }
            if (clientId.isEmpty() || engines.isEmpty()) {
                continue;
            }
            const QString client = QString::fromLatin1(driver + '@' + pdev + '#' + clientId);
            if (seenClients.contains(client)) {
                continue;
            }
            seenClients.insert(client);
            for (auto it = engines.cbegin(); it != engines.cend(); ++it) {
                out.insert(client + u'|' + QString::fromLatin1(it.key()), it.value());
            }
        }
    }
    return snap;
}

QStringList gpuBusyFiles() {
    static const QRegularExpression k_cardRe(u"^card\\d+$"_s);

    QStringList files;
    QDirIterator it(u"/sys/class/drm"_s, QDir::Dirs | QDir::NoDotAndDotDot);
    while (it.hasNext()) {
        const QString path = it.next();
        if (!k_cardRe.match(it.fileName()).hasMatch()) {
            continue;
        }
        const QString busy = path + u"/device/gpu_busy_percent"_s;
        if (QFile::exists(busy)) {
            files << busy;
        }
    }
    return files;
}

// Intel xe: per GT (graphics, media) the milliseconds it has spent idle (power-
// gated). Readable without root, unlike the PMU; busy = the share of wall time it
// wasn't idle between two reads.
QStringList xeIdleFiles() {
    static const QRegularExpression k_cardRe(u"^card\\d+$"_s);

    QStringList files;
    QDirIterator it(u"/sys/class/drm"_s, QDir::Dirs | QDir::NoDotAndDotDot);
    while (it.hasNext()) {
        const QString path = it.next();
        if (!k_cardRe.match(it.fileName()).hasMatch()) {
            continue;
        }
        const QDir device(path + u"/device"_s);
        for (const QString& tile : device.entryList({ u"tile*"_s }, QDir::Dirs | QDir::NoDotAndDotDot)) {
            const QDir tileDir(device.filePath(tile));
            for (const QString& gt : tileDir.entryList({ u"gt*"_s }, QDir::Dirs | QDir::NoDotAndDotDot)) {
                const QString idle = tileDir.filePath(gt) + u"/gtidle/idle_residency_ms"_s;
                if (QFile::exists(idle)) {
                    files << idle;
                }
            }
        }
        if (!files.isEmpty()) {
            break; // one card
        }
    }
    return files;
}

QString cleanName(QString s) {
    static const QRegularExpression k_noise(u"\\(R\\)|\\(TM\\)|Graphics"_s, QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression k_spaces(u"\\s+"_s);
    s.replace(k_noise, {});
    s.replace(k_spaces, u" "_s);
    return s.trimmed();
}

QString parseGlxinfoName(const QByteArray& out) {
    const QStringList lines = QString::fromUtf8(out).split(u'\n');
    for (const QString& line : lines) {
        const qsizetype idx = line.indexOf(u"Device:"_s);
        if (idx < 0) {
            continue;
        }

        QString rest = line.mid(idx + 7);
        const qsizetype paren = rest.indexOf(u'(');
        if (paren >= 0) {
            rest = rest.left(paren);
        }

        const QString cleaned = cleanName(rest);
        if (!cleaned.isEmpty()) {
            return cleaned;
        }
    }

    return {};
}

QString parseLspciName(const QByteArray& out) {
    static const QRegularExpression k_lineRe(u"vga|3d controller|display"_s, QRegularExpression::CaseInsensitiveOption);

    const QStringList lines = QString::fromUtf8(out).split(u'\n');
    QString match;
    for (const QString& line : lines) {
        if (k_lineRe.match(line).hasMatch()) {
            match = line;
            break;
        }
    }

    if (match.isEmpty()) {
        return {};
    }

    // Intel Lunar Lake: "Core Ultra 200V Series Processors Arc Graphics 130V/140V GPU";
    // the CPU says which (Ultra 5: 130V, Ultra 7 and 9: 140V)
    static const QRegularExpression k_arcRe(u"(Arc)\\s+Graphics\\s+([0-9A-Z/]+)"_s);
    const auto arc = k_arcRe.match(match);
    if (arc.hasMatch()) {
        QString model = arc.captured(2);
        if (model == u"130V/140V"_s) {
            QFile cpu(u"/proc/cpuinfo"_s);
            if (cpu.open(QIODevice::ReadOnly | QIODevice::Text)) {
                static const QRegularExpression k_ultraRe(u"Ultra (\\d)"_s);
                const auto ultra = k_ultraRe.match(QString::fromUtf8(cpu.read(4096)));
                if (ultra.hasMatch()) {
                    model = ultra.captured(1) == u"5"_s ? u"130V"_s : u"140V"_s;
                }
            }
        }
        return u"Intel Arc "_s + model;
    }

    static const QRegularExpression k_bracketRe(u"\\[([^\\]]+)\\][^\\[]*$"_s);
    const auto bracket = k_bracketRe.match(match);
    if (bracket.hasMatch()) {
        return cleanName(bracket.captured(1));
    }

    // Split on a colon followed by whitespace so the PCI slot ("00:02.0") is not
    // mistaken for the class/name separator ("controller: Device").
    static const QRegularExpression k_colonRe(u":\\s+(.+)"_s);
    const auto colon = k_colonRe.match(match);
    if (colon.hasMatch()) {
        return cleanName(colon.captured(1));
    }

    return {};
}

struct NameSource {
    QString program;
    QStringList args;
    QString (*parse)(const QByteArray&);
};

// Name probes in priority order; the first non-empty result wins.
const std::array<NameSource, 2>& nameSources() {
    static const std::array<NameSource, 2> k_sources = {
        {
            {
                .program = u"lspci"_s,
                .args = {},
                .parse = &parseLspciName,
            },
            {
                .program = u"glxinfo"_s,
                .args = { u"-B"_s },
                .parse = &parseGlxinfoName,
            },
        },
    };
    return k_sources;
}

} // namespace

Gpu::Gpu(QObject* parent)
    : TickingService(parent) {
    m_busyFiles = gpuBusyFiles();
    m_xeIdleFiles = xeIdleFiles();

    const auto* svc = caelestia::shell::config::ConfigSingleton::instance()->services();
    m_userType = svc->gpuType();
    QObject::connect(svc, &caelestia::shell::config::ServiceConfig::gpuTypeChanged, this, [this, svc] {
        const GpuType value = svc->gpuType();
        if (value == m_userType) {
            return;
        }
        m_userType = value;
        resolveGpu();
    });

    resolveGpu();
}

GpuType Gpu::type() const {
    return m_type;
}

QString Gpu::name() const {
    return m_name;
}

bool Gpu::detecting() const {
    return m_detecting;
}

qreal Gpu::percentage() const {
    return m_percentage;
}

qreal Gpu::temperature() const {
    return m_temperature;
}

void Gpu::setType(GpuType value) {
    if (value == m_type) {
        return;
    }
    m_type = value;
    if (m_type == GpuType::None) {
        resetUsage();
    }
    emit typeChanged();
}

void Gpu::setName(QString value) {
    if (value == m_name) {
        return;
    }
    m_name = std::move(value);
    emit nameChanged();
}

void Gpu::setDetecting(bool value) {
    if (value == m_detecting) {
        return;
    }
    m_detecting = value;
    emit detectingChanged();
}

void Gpu::tick() {
    if (m_type == GpuType::Generic) {
        readGenericUsage();
        readGpuTemperature();
    } else {
        resetUsage();
    }
}

void Gpu::resolveGpu() {
    // Supersede any chain still in flight so its callbacks cannot write stale state
    const int generation = ++m_generation;

    // Auto: a GPU whose load the kernel reports (amdgpu's busy file, xe's GT idle
    // time). The old Nvidia choice (config files from before) reads the same way.
    const bool readable = !m_busyFiles.isEmpty() || !m_xeIdleFiles.isEmpty();
    if (m_userType == GpuType::Auto || m_userType == GpuType::Nvidia) {
        setType(readable ? GpuType::Generic : GpuType::None);
    } else {
        setType(m_userType);
    }

    if (m_type == GpuType::None) {
        setName({});
        setDetecting(false);
        return;
    }

    setName({});
    setDetecting(true);
    tryNameSource(0, generation);
}

void Gpu::tryNameSource(int index, int generation) {
    const NameSource& src = nameSources().at(static_cast<std::size_t>(index));
    runProcess(src.program, src.args, [this, index, generation, parse = src.parse](const QByteArray& out) {
        finishNameSource(index, generation, parse(out));
    });
}

void Gpu::finishNameSource(int index, int generation, QString name) {
    if (generation != m_generation) {
        return; // superseded by a newer resolution
    }

    if (!name.isEmpty()) {
        setName(std::move(name));
        setDetecting(false);
        return;
    }

    // Fall through to the next source
    const int next = index + 1;
    if (next < static_cast<int>(nameSources().size())) {
        tryNameSource(next, generation);
    } else {
        setName({});
        setDetecting(false);
    }
}

void Gpu::runProcess(const QString& program, const QStringList& args, std::function<void(const QByteArray&)> callback) {
    auto* proc = new QProcess(this);
    proc->setStandardErrorFile(QProcess::nullDevice());

    // Deliver the result exactly once, then tear the process down. A crash, a missing
    // binary or a failed run yields empty output so the caller can fall through
    // gracefully: only FailedToStart skips finished(), and a crash reports CrashExit there.
    const auto finish = [proc, callback = std::move(callback)](const QByteArray& out) {
        callback(out);
        proc->deleteLater();
    };

    QObject::connect(proc, &QProcess::finished, this, [finish, proc](int code, QProcess::ExitStatus status) {
        const bool ok = status == QProcess::NormalExit && code == 0; // Fail on crashes and non-zero exit codes
        finish(ok ? proc->readAllStandardOutput() : QByteArray());
    });
    QObject::connect(proc, &QProcess::errorOccurred, this, [finish](QProcess::ProcessError err) {
        if (err == QProcess::FailedToStart) {
            finish(QByteArray());
        }
    });

    proc->start(program, args);
}

void Gpu::readGenericUsage() {
    qreal sum = 0.0;
    int count = 0;
    for (const QString& path : std::as_const(m_busyFiles)) {
        QFile f(path);
        if (!f.open(QIODevice::ReadOnly | QIODevice::Text)) {
            continue;
        }
        bool ok = false;
        const qreal v = f.readAll().trimmed().toDouble(&ok);
        f.close();
        if (ok) {
            sum += v;
            ++count;
        }
    }
    if (count > 0) {
        const qreal newPerc = sum / count / 100.0;
        if (std::abs(newPerc - m_percentage) > 0.0001) {
            m_percentage = newPerc;
            emit percentageChanged();
        }
        return;
    }

    // Intel xe: prefer true hardware engine utilization via DRM fdinfo
    // (falling back to GT non-C6 residency if no DRM clients are readable).
    if (!m_xeIdleFiles.isEmpty()) {
        readDrmEngineUsage();
    }
}

void Gpu::readDrmEngineUsage() {
    // Walking every process's open files costs CPU: every few seconds is enough for a meter
    if (m_drmReading || (m_drmClock.isValid() && m_drmClock.elapsed() < 3000)) {
        return;
    }
    m_drmClock.start();
    m_drmReading = true;
    auto* watcher = new QFutureWatcher<DrmEngineSnapshot>(this);
    QObject::connect(watcher, &QFutureWatcher<DrmEngineSnapshot>::finished, this, [this, watcher] {
        m_drmReading = false;
        const auto snap = watcher->result();
        watcher->deleteLater();
        const auto& cur = snap.counters;
        if (cur.isEmpty()) {
            m_drmPrevCounters.clear();
            m_drmHasPrev = false;
            readXeIdleFallback();
            return;
        }
        QHash<QString, QPair<quint64, quint64>> classes;
        if (m_drmHasPrev) {
            for (auto it = cur.cbegin(); it != cur.cend(); ++it) {
                const auto old = m_drmPrevCounters.constFind(it.key());
                if (old == m_drmPrevCounters.cend() || it.value().first < old->first || it.value().second <= old->second) {
                    continue;
                }
                const QString cls = it.key().section(u'|', 1);
                auto& agg = classes[cls];
                agg.first += it.value().first - old->first;
                agg.second = std::max(agg.second, it.value().second - old->second);
            }
        }
        m_drmPrevCounters = cur;
        if (m_drmHasPrev) {
            qreal busiest = 0.0;
            for (auto it = classes.cbegin(); it != classes.cend(); ++it) {
                if (it.value().second > 0) {
                    // Busy share of the engine class's time, like Task Manager's per-engine graphs
                    const qreal util = std::clamp(static_cast<qreal>(it.value().first) / static_cast<qreal>(it.value().second), 0.0, 1.0);
                    busiest = std::max(busiest, util);
                }
            }
            if (std::abs(busiest - m_percentage) > 0.0001) {
                m_percentage = busiest;
                emit percentageChanged();
            }
        }
        m_drmHasPrev = true;
    });
    watcher->setFuture(QtConcurrent::run(&scanDrmEngineCounters));
}

void Gpu::readXeIdleFallback() {
    if (m_xeIdleFiles.isEmpty()) {
        return;
    }
    const qint64 now = m_xeClock.isValid() ? m_xeClock.elapsed() : 0;
    if (!m_xeClock.isValid()) {
        m_xeClock.start();
    }
    QList<qint64> idle;
    idle.reserve(m_xeIdleFiles.size());
    for (const QString& path : std::as_const(m_xeIdleFiles)) {
        QFile f(path);
        idle << (f.open(QIODevice::ReadOnly | QIODevice::Text) ? f.readAll().trimmed().toLongLong() : -1);
    }
    const qint64 dt = now - m_xePrevAt;
    if (m_xePrevIdle.size() == idle.size() && dt > 0) {
        qreal busiest = 0.0;
        for (qsizetype i = 0; i < idle.size(); ++i) {
            if (idle.at(i) < 0 || m_xePrevIdle.at(i) < 0) {
                continue;
            }
            const qreal busy = 1.0 - static_cast<qreal>(idle.at(i) - m_xePrevIdle.at(i)) / static_cast<qreal>(dt);
            busiest = std::max(busiest, std::clamp(busy, 0.0, 1.0));
        }
        if (std::abs(busiest - m_percentage) > 0.0001) {
            m_percentage = busiest;
            emit percentageChanged();
        }
    }
    m_xePrevIdle = idle;
    m_xePrevAt = now;
}

void Gpu::readGpuTemperature() {
    const auto t = sensorslib::gpuPciAverageTemp();
    const qreal newTemp = t.value_or(0.0);
    if (std::abs(newTemp - m_temperature) > 0.05) {
        m_temperature = newTemp;
        emit temperatureChanged();
    }
}

void Gpu::resetUsage() {
    m_drmPrevCounters.clear();
    m_drmHasPrev = false;
    m_drmClock.invalidate();
    m_xePrevIdle.clear();
    if (std::abs(m_percentage) > 0.0001) {
        m_percentage = 0.0;
        emit percentageChanged();
    }
    if (std::abs(m_temperature) > 0.05) {
        m_temperature = 0.0;
        emit temperatureChanged();
    }
}

} // namespace caelestia::shell::services
