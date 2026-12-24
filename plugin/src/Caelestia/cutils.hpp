#pragma once

#include <qimage.h>
#include <qlist.h>
#include <qobject.h>
#include <qqmlintegration.h>
#include <qquickitem.h>
#include <qsize.h>
#include <qvariant.h>

namespace caelestia::shell {

class CUtils : public QObject {
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON

    Q_PROPERTY(QString version READ version CONSTANT)
    Q_PROPERTY(QString qtVersion READ qtVersion CONSTANT)

public:
    // No-op for declaring variable/expression dependencies in QML bindings
    Q_INVOKABLE static void dependency(const QVariant& value);

    Q_INVOKABLE void saveItem(
        QQuickItem* target, const QUrl& path, const QJSValue& onSaved = {}, const QJSValue& onFailed = {});
    // onGrabbed: the picture is taken (what showed it may go), before it's written
    Q_INVOKABLE void saveItem(QQuickItem* target, const QUrl& path, const QRect& rect, const QJSValue& onSaved = {},
        const QJSValue& onFailed = {}, const QJSValue& onGrabbed = {});

    // Writes a picture in the format of its name (away from the GUI thread; the old file stays until the
    // new one is whole). What has no transparency gets a white ground. done(ok)
    // Of a grabbed picture meant to be `full` large only the top left `size` counts
    Q_INVOKABLE void writeImage(const QImage& image, const QSize& full, const QSize& size, const QString& path,
        int quality, const QJSValue& done);
    // A small square copy of a picture (a file, or one an image provider has) in `dir`, named by what it
    // shows: the same one twice is one file. done(path), empty when there is none
    Q_INVOKABLE void keepPicture(const QUrl& source, int size, const QString& dir, const QJSValue& done);
    Q_INVOKABLE static bool saveImage(
        const QImage& image, const QSize& full, const QSize& size, const QString& path);
    // The endings of the picture files that can be opened here
    Q_INVOKABLE static QStringList imageFormats();
    Q_INVOKABLE static bool copyFile(const QUrl& source, const QUrl& target, bool overwrite = true);
    Q_INVOKABLE static bool deleteFile(const QUrl& path);
    Q_INVOKABLE static QString toLocalFile(const QUrl& url);
    Q_INVOKABLE static bool fileExists(const QString& path);
    // The key's name as Hyprland takes it ("ş" -> "scedilla"), empty when there is no such key
    Q_INVOKABLE static QString keyName(const QString& text);
    Q_INVOKABLE static bool hasGameWindow(const QList<int>& pids);

    Q_INVOKABLE static qreal clamp(qreal value, qreal min, qreal max);

    Q_INVOKABLE static QString enumToString(QObject* target, const QString& property, const QVariant& value = {});

    Q_INVOKABLE static QQuickItem* findChild(QQuickItem* root, const QString& name);
    Q_INVOKABLE static QList<QQuickItem*> findChildren(QQuickItem* root, const QString& name);
    Q_INVOKABLE static QList<QQuickItem*> findChildrenMatching(QQuickItem* root, const QString& pattern);

    [[nodiscard]] static QString version();
    [[nodiscard]] static QString qtVersion();
};

} // namespace caelestia::shell
