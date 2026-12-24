#pragma once

#include <qobject.h>
#include <qqmlintegration.h>
#include <qvariant.h>

namespace caelestia::shell::services {

// The laptop's own readings from /sys (fans, temperatures, battery, charger, webcam, light), read in one
// go on a worker thread: some of them ask the firmware, which takes its time.
class LaptopSensors : public QObject {
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON

public:
    explicit LaptopSensors(QObject* parent = nullptr);

    // Answered by `readings`; asked again while one is under way: nothing
    Q_INVOKABLE void read();

    // Raw numbers as the kernel gives them; what isn't there is left out.
    // `root` is "/sys" (tests: a made up one)
    [[nodiscard]] Q_INVOKABLE static QVariantMap collect(const QString& root = QStringLiteral("/sys"));

signals:
    void readings(const QVariantMap& values);

private:
    bool m_reading = false;
};

} // namespace caelestia::shell::services
