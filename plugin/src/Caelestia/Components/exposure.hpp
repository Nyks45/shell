#pragma once

#include <qobject.h>
#include <qpointer.h>
#include <qqmlintegration.h>
#include <qquickitem.h>
#include <qquickwindow.h>

namespace caelestia::shell::components {

// Exposure.exposed on an item: its window is really shown. False on a hidden workspace too, which
// `visible` doesn't know (the compositor tells the window it is suspended).
class Exposure : public QObject {
    Q_OBJECT
    QML_ELEMENT
    QML_UNCREATABLE("Attached property only")
    QML_ATTACHED(Exposure)

    Q_PROPERTY(bool exposed READ exposed NOTIFY exposedChanged FINAL)

public:
    explicit Exposure(QObject* parent);

    static Exposure* qmlAttachedProperties(QObject* object);

    [[nodiscard]] bool exposed() const;

    bool eventFilter(QObject* watched, QEvent* event) override;

signals:
    void exposedChanged();

private:
    void setWindow(QQuickWindow* window);
    void update();

    QPointer<QQuickWindow> m_window;
    bool m_exposed = false;
};

} // namespace caelestia::shell::components
