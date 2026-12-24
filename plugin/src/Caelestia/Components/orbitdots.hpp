#pragma once

#include <qcolor.h>
#include <qqmlintegration.h>
#include <qquickitem.h>

namespace caelestia::shell::components {

// The dots circling the lock screen's black hole, all in one piece: 90 items with their own bindings
// were some 86,000 script calls a second at 120 Hz.
class OrbitDots : public QQuickItem {
    Q_OBJECT
    QML_NAMED_ELEMENT(OrbitDots)

    Q_PROPERTY(int count MEMBER m_count NOTIFY changed FINAL)
    // Those before the hole, or those behind it
    Q_PROPERTY(bool front MEMBER m_front NOTIFY changed FINAL)
    Q_PROPERTY(qreal phase MEMBER m_phase NOTIFY changed FINAL)
    Q_PROPERTY(qreal pulse MEMBER m_pulse NOTIFY changed FINAL)
    Q_PROPERTY(qreal pulseGain MEMBER m_pulseGain NOTIFY changed FINAL)
    Q_PROPERTY(qreal tilt MEMBER m_tilt NOTIFY changed FINAL)
    // The hole's radius
    Q_PROPERTY(qreal radius MEMBER m_radius NOTIFY changed FINAL)
    // The music's ten bands, round the circle
    Q_PROPERTY(QList<qreal> levels MEMBER m_levels NOTIFY changed FINAL)
    Q_PROPERTY(QColor color MEMBER m_color NOTIFY changed FINAL)
    // Every third
    Q_PROPERTY(QColor accent MEMBER m_accent NOTIFY changed FINAL)

public:
    explicit OrbitDots(QQuickItem* parent = nullptr);

signals:
    void changed();

protected:
    QSGNode* updatePaintNode(QSGNode* old, UpdatePaintNodeData* data) override;

private:
    int m_count = 90;
    bool m_front = false;
    qreal m_phase = 0;
    qreal m_pulse = 0;
    qreal m_pulseGain = 0;
    qreal m_tilt = 1;
    qreal m_radius = 0;
    QList<qreal> m_levels;
    QColor m_color = Qt::white;
    QColor m_accent = Qt::white;
};

} // namespace caelestia::shell::components
