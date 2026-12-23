#include "screenkeeper.hpp"

#include <qdbusconnection.h>
#include <qdbusconnectioninterface.h>
#include <qdbuserror.h>
#include <qdbusmessage.h>
#include <qdbusreply.h>
#include <qfile.h>
#include <qjsonarray.h>
#include <qjsondocument.h>
#include <qjsonobject.h>
#include <qloggingcategory.h>
#include <qsavefile.h>
#include <qstandardpaths.h>

#include <algorithm>

namespace {

Q_LOGGING_CATEGORY(lcScreenKeeper, "caelestia.services.screenkeeper", QtInfoMsg)

} // namespace

namespace caelestia::shell::services {

using Qt::StringLiterals::operator""_s;

namespace {

const QString k_service = u"org.freedesktop.ScreenSaver"_s;
// (Chromium and the portal ask at the first path, older programs at the second)
const QStringList k_paths = { u"/org/freedesktop/ScreenSaver"_s, u"/ScreenSaver"_s };
// More than this many at once is a program gone wrong
constexpr qsizetype k_most = 256;

} // namespace

ScreenKeeper::ScreenKeeper(QObject* parent)
    : QObject(parent) {
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;

    m_watcher.setConnection(bus);
    m_watcher.setWatchMode(QDBusServiceWatcher::WatchForUnregistration);
    connect(&m_watcher, &QDBusServiceWatcher::serviceUnregistered, this, &ScreenKeeper::dropOwner);

    for (const auto& path : k_paths)
        bus.registerObject(path, this, QDBusConnection::ExportScriptableContents);
    m_registered = bus.registerService(k_service);
    if (!m_registered)
        qCWarning(lcScreenKeeper) << "Somebody else answers to" << k_service << bus.lastError().message();
    else
        restore();
}

ScreenKeeper::~ScreenKeeper() {
    auto bus = QDBusConnection::sessionBus();
    if (m_registered)
        bus.unregisterService(k_service);
    for (const auto& path : k_paths)
        bus.unregisterObject(path);
}

bool ScreenKeeper::active() const {
    return std::ranges::any_of(m_requests, [](const Request& r) {
        return !r.sound;
    });
}

QStringList ScreenKeeper::apps() const {
    QStringList apps;
    for (const auto& request : m_requests) {
        if (!request.sound && !apps.contains(request.app))
            apps.append(request.app);
    }
    return apps;
}

quint32 ScreenKeeper::Inhibit(const QString& application, const QString& reason) {
    if (!calledFromDBus())
        return 0;
    if (m_requests.size() >= k_most) {
        sendErrorReply(QDBusError::LimitsExceeded, u"Too many requests"_s);
        return 0;
    }
    do {
        ++m_next;
    } while (m_next == 0 || m_requests.contains(m_next));

    const auto owner = message().service();
    // (Firefox and Chromium also ask for music in a tab)
    const auto sound = reason == u"audio-playing"_s || reason == u"Playing audio"_s;
    m_requests.insert(
        m_next, { .owner = owner, .app = (application.isEmpty() ? reason : application).left(80), .sound = sound });
    m_watcher.addWatchedService(owner);
    if (!sound)
        qCInfo(lcScreenKeeper) << "Screen kept on by" << application.left(80) << reason.left(80);
    save();
    emit changed();
    return m_next;
}

void ScreenKeeper::UnInhibit(quint32 cookie) {
    const auto it = m_requests.constFind(cookie);
    if (it == m_requests.cend())
        return;
    const auto owner = it->owner;
    m_requests.erase(it);
    if (std::ranges::none_of(m_requests, [&owner](const Request& r) {
            return r.owner == owner;
        }))
        m_watcher.removeWatchedService(owner);
    qCInfo(lcScreenKeeper) << "Request ended," << m_requests.size() << "left";
    save();
    emit changed();
}

bool ScreenKeeper::GetActive() const {
    return false;
}

void ScreenKeeper::SimulateUserActivity() {}

void ScreenKeeper::dropOwner(const QString& owner) {
    m_watcher.removeWatchedService(owner);
    if (m_requests.removeIf([&owner](const auto& it) {
            return it.value().owner == owner;
        }) > 0) {
        save();
        emit changed();
    }
}

QString ScreenKeeper::file() {
    const auto dir = QStandardPaths::writableLocation(QStandardPaths::GenericStateLocation);
    return dir.isEmpty() ? QString() : dir + u"/caelestia/screenkeeper.json"_s;
}

// Which session bus this is: names on it mean nothing on another (the next login's)
QString ScreenKeeper::busId() {
    const QDBusReply<QString> id = QDBusConnection::sessionBus().interface()->call(u"GetId"_s);
    return id.isValid() ? id.value() : QString();
}

void ScreenKeeper::restore() {
    QFile f(file());
    if (f.fileName().isEmpty() || !f.open(QIODevice::ReadOnly))
        return;
    const auto root = QJsonDocument::fromJson(f.readAll()).object();
    if (root.value(u"bus"_s).toString() != busId())
        return;
    m_next = static_cast<quint32>(root.value(u"next"_s).toDouble());
    const auto bus = QDBusConnection::sessionBus();
    for (const auto& value : root.value(u"requests"_s).toArray()) {
        const auto o = value.toObject();
        const auto owner = o.value(u"owner"_s).toString();
        // (watched first: one that ends right now isn't missed)
        m_watcher.addWatchedService(owner);
        if (owner.isEmpty() || m_requests.size() >= k_most || !bus.interface()->isServiceRegistered(owner)) {
            m_watcher.removeWatchedService(owner);
            continue;
        }
        m_requests.insert(static_cast<quint32>(o.value(u"cookie"_s).toDouble()),
            { .owner = owner, .app = o.value(u"app"_s).toString(), .sound = o.value(u"sound"_s).toBool() });
    }
    if (!m_requests.isEmpty())
        qCInfo(lcScreenKeeper) << m_requests.size() << "requests from before the shell started still stand";
}

void ScreenKeeper::save() const {
    const auto path = file();
    if (path.isEmpty())
        return;
    QJsonArray list;
    for (auto it = m_requests.cbegin(); it != m_requests.cend(); ++it)
        list.append(QJsonObject{ { u"cookie"_s, static_cast<double>(it.key()) }, { u"owner"_s, it->owner },
            { u"app"_s, it->app }, { u"sound"_s, it->sound } });
    QSaveFile f(path);
    if (f.open(QIODevice::WriteOnly)) {
        f.write(QJsonDocument(QJsonObject{ { u"bus"_s, busId() }, { u"next"_s, static_cast<double>(m_next) }, { u"requests"_s, list } })
                .toJson(QJsonDocument::Compact));
        f.commit();
    }
}

} // namespace caelestia::shell::services
