#include "exposure.hpp"

#include <qcoreevent.h>

namespace caelestia::shell::components {

Exposure::Exposure(QObject* parent)
    : QObject(parent) {
    if (auto* item = qobject_cast<QQuickItem*>(parent)) {
        connect(item, &QQuickItem::windowChanged, this, &Exposure::setWindow);
        setWindow(item->window());
    }
}

Exposure* Exposure::qmlAttachedProperties(QObject* object) {
    return new Exposure(object);
}

bool Exposure::exposed() const {
    return m_exposed;
}

bool Exposure::eventFilter(QObject* watched, QEvent* event) {
    // Sent before the window itself has handled it: look afterwards
    if (watched == m_window && (event->type() == QEvent::Expose || event->type() == QEvent::Hide))
        QMetaObject::invokeMethod(this, &Exposure::update, Qt::QueuedConnection);
    return QObject::eventFilter(watched, event);
}

void Exposure::setWindow(QQuickWindow* window) {
    if (m_window)
        m_window->removeEventFilter(this);
    m_window = window;
    if (m_window)
        m_window->installEventFilter(this);
    update();
}

void Exposure::update() {
    const bool exposed = m_window && m_window->isExposed();
    if (exposed == m_exposed)
        return;
    m_exposed = exposed;
    emit exposedChanged();
}

} // namespace caelestia::shell::components
