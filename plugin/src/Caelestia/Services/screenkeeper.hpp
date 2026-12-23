#pragma once

#include <qdbuscontext.h>
#include <qdbusservicewatcher.h>
#include <qmap.h>
#include <qobject.h>
#include <qqmlintegration.h>
#include <qstring.h>
#include <qstringlist.h>

namespace caelestia::shell::services {

// Apps asking for the screen to stay on (org.freedesktop.ScreenSaver): browsers with a video, Discord with
// a stream or a call, and everything that asks through the desktop portal. On Hyprland nothing answers to
// that name, so their requests went nowhere and the screen turned off in the middle of a stream.
class ScreenKeeper : public QObject, protected QDBusContext {
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.ScreenSaver")

    // Somebody asks now, and who
    Q_PROPERTY(bool active READ active NOTIFY changed)
    Q_PROPERTY(QStringList apps READ apps NOTIFY changed)

public:
    explicit ScreenKeeper(QObject* parent = nullptr);
    ~ScreenKeeper() override;

    [[nodiscard]] bool active() const;
    [[nodiscard]] QStringList apps() const;

    Q_SCRIPTABLE quint32 Inhibit(const QString& application, const QString& reason);
    Q_SCRIPTABLE void UnInhibit(quint32 cookie);
    Q_SCRIPTABLE [[nodiscard]] bool GetActive() const;
    Q_SCRIPTABLE void SimulateUserActivity();

signals:
    void changed();
    // (the portal listens for it; the screensaver itself never runs here)
    Q_SCRIPTABLE void ActiveChanged(bool active); // NOLINT(readability-identifier-naming)

private:
    struct Request {
        QString owner; // its bus name: a program that ends takes its requests along
        QString app;
        bool sound = false; // only sound plays: known, but no reason for the screen to stay on
    };

    void dropOwner(const QString& owner);
    // The requests outlive this shell (a restart in the middle of a film): apps ask only once
    [[nodiscard]] static QString file();
    [[nodiscard]] static QString busId();
    void restore();
    void save() const;

    QDBusServiceWatcher m_watcher;
    QMap<quint32, Request> m_requests;
    quint32 m_next = 0;
    bool m_registered = false;
};

} // namespace caelestia::shell::services
