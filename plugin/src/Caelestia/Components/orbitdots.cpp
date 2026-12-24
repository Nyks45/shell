#include "orbitdots.hpp"

#include <array>
#include <cmath>

#include <qquickwindow.h>
#include <qsggeometry.h>
#include <qsgnode.h>
#include <qsgvertexcolormaterial.h>

namespace caelestia::shell::components {

namespace {

constexpr int SIDES = 12;
constexpr int VERTICES = 1 + SIDES * 2; // the middle, the full circle, and a soft edge around it
constexpr int INDICES = SIDES * 9;
constexpr double TURN = 2 * M_PI;

double rand01(double seed) {
    const double x = std::sin(seed * 12.9898 + 78.233) * 43758.5453;
    return x - std::floor(x);
}

} // namespace

OrbitDots::OrbitDots(QQuickItem* parent)
    : QQuickItem(parent) {
    setFlag(ItemHasContents);
    connect(this, &OrbitDots::changed, this, &QQuickItem::update);
}

QSGNode* OrbitDots::updatePaintNode(QSGNode* old, UpdatePaintNodeData* /*data*/) {
    auto* node = static_cast<QSGGeometryNode*>(old);
    const int count = std::clamp(m_count, 0, 2000);
    if (count == 0 || m_radius <= 0) {
        delete node;
        return nullptr;
    }
    if (!node) {
        node = new QSGGeometryNode;
        node->setMaterial(new QSGVertexColorMaterial);
        node->setFlags(QSGNode::OwnsMaterial | QSGNode::OwnsGeometry);
    }
    auto* geometry = node->geometry();
    if (!geometry || geometry->vertexCount() != count * VERTICES) {
        geometry = new QSGGeometry(
            QSGGeometry::defaultAttributes_ColoredPoint2D(), count * VERTICES, count * INDICES, QSGGeometry::UnsignedShortType);
        geometry->setDrawingMode(QSGGeometry::DrawTriangles);
        geometry->setVertexDataPattern(QSGGeometry::StreamPattern);
        auto* index = geometry->indexDataAsUShort();
        for (int i = 0; i < count; ++i) {
            const int middle = i * VERTICES;
            for (int s = 0; s < SIDES; ++s) {
                const int next = (s + 1) % SIDES;
                const int in = middle + 1 + s, inNext = middle + 1 + next;
                const int out = in + SIDES, outNext = inNext + SIDES;
                for (const int v : { middle, in, inNext, in, out, outNext, in, outNext, inNext })
                    *index++ = static_cast<quint16>(v);
            }
        }
        node->setGeometry(geometry);
    }

    static const auto CIRCLE = [] {
        std::array<std::pair<double, double>, SIDES> c;
        for (int s = 0; s < SIDES; ++s)
            c[static_cast<size_t>(s)] = { std::cos(TURN * s / SIDES), std::sin(TURN * s / SIDES) };
        return c;
    }();

    const double soft = 0.5 / (window() ? window()->effectiveDevicePixelRatio() : 1.0);
    const double midX = width() / 2, midY = height() / 2;
    auto* vertex = geometry->vertexDataAsColoredPoint2D();
    for (int i = 0; i < count; ++i) {
        const double ring = 1.5 + rand01(i + 1) * 1.9;
        const double angle = rand01(i + 50) * TURN + m_phase / std::pow(ring, 1.5);
        const double sine = std::sin(angle);
        if ((sine > 0) != m_front) {
            for (int v = 0; v < VERTICES; ++v)
                (vertex++)->set(0, 0, 0, 0, 0, 0);
            continue;
        }
        double level = 0;
        if (m_levels.size() == 10) {
            const double at = std::fmod(std::fmod(angle + M_PI / 2, TURN) + TURN, TURN) / TURN * 10;
            const int low = static_cast<int>(at) % 10;
            const double mix = at - std::floor(at);
            level = m_levels[low] * (1 - mix) + m_levels[(low + 1) % 10] * mix;
        }
        const double r = (3 + 2.5 * m_pulse + 4 * level) / 2;
        const double away = ring * m_radius * (1 + m_pulseGain * m_pulse + 0.25 * level);
        const double x = midX + std::cos(angle) * away, y = midY + sine * away * m_tilt;
        const auto& c = i % 3 == 0 ? m_accent : m_color;
        const double alpha = std::clamp(0.75 + 0.25 * level, 0.0, 1.0) * static_cast<double>(c.alphaF());
        const auto part = [alpha](double v) {
            return static_cast<uchar>(std::lround(v * alpha * 255));
        };
        const uchar red = part(c.redF()), green = part(c.greenF()), blue = part(c.blueF()), full = part(1);
        (vertex++)->set(static_cast<float>(x), static_cast<float>(y), red, green, blue, full);
        for (const auto& [cx, cy] : CIRCLE)
            (vertex++)->set(static_cast<float>(x + cx * (r - soft)), static_cast<float>(y + cy * (r - soft)), red, green, blue, full);
        for (const auto& [cx, cy] : CIRCLE)
            (vertex++)->set(static_cast<float>(x + cx * (r + soft)), static_cast<float>(y + cy * (r + soft)), 0, 0, 0, 0);
    }
    geometry->markVertexDataDirty();
    node->markDirty(QSGNode::DirtyGeometry);
    return node;
}

} // namespace caelestia::shell::components
