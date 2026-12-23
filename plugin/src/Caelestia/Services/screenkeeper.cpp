#include "screenkeeper.hpp"

#include <qdbusconnection.h>
#include <qdbuserror.h>
#include <qdbusmessage.h>
#include <qloggingcategory.h>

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
}

ScreenKeeper::~ScreenKeeper() {
    auto bus = QDBusConnection::sessionBus();
    if (m_registered)
        bus.unregisterService(k_service);
    for (const auto& path : k_paths)
        bus.unregisterObject(path);
}

bool ScreenKeeper::active() const {
    return !m_requests.isEmpty();
}

QStringList ScreenKeeper::apps() const {
    QStringList apps;
    for (const auto& request : m_requests) {
        if (!apps.contains(request.app))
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
    m_requests.insert(m_next, { .owner = owner, .app = (application.isEmpty() ? reason : application).left(80) });
    m_watcher.addWatchedService(owner);
    qCInfo(lcScreenKeeper) << "Screen kept on by" << application.left(80) << reason.left(80);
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
        }) > 0)
        emit changed();
}

} // namespace caelestia::shell::services
