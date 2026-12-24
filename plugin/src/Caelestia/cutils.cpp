#include "cutils.hpp"

#include <xkbcommon/xkbcommon.h>
#include <qcryptographichash.h>
#include <qdir.h>
#include <qfileinfo.h>
#include <qimage.h>
#include <qimagereader.h>
#include <qimagewriter.h>
#include <qloggingcategory.h>
#include <qmetaobject.h>
#include <qpainter.h>
#include <qqmlengine.h>
#include <qquickimageprovider.h>
#include <qquickitemgrabresult.h>
#include <qquickwindow.h>
#include <qregularexpression.h>
#include <qsavefile.h>
#include <qtconcurrentrun.h>

#include <fcntl.h>
#include <algorithm>
#include <string_view>
#include <unistd.h>

#include "util/metaenum.hpp"

namespace {

Q_LOGGING_CATEGORY(lcCUtils, "caelestia.cutils", QtInfoMsg)

} // namespace

namespace caelestia::shell {

void CUtils::dependency(const QVariant& value) {
    Q_UNUSED(value);
}

void CUtils::saveItem(QQuickItem* target, const QUrl& path, const QJSValue& onSaved, const QJSValue& onFailed) {
    this->saveItem(target, path, QRect(), onSaved, onFailed);
}

void CUtils::saveItem(
    QQuickItem* target, const QUrl& path, const QRect& rect, const QJSValue& onSaved, const QJSValue& onFailed, const QJSValue& onGrabbed) {
    const auto fail = [&onFailed, &path] {
        if (onFailed.isCallable())
            onFailed.call({ path.toLocalFile() });
    };

    if (!target) {
        qCWarning(lcCUtils) << "saveItem: a target is required";
        fail();
        return;
    }

    if (!path.isLocalFile()) {
        qCWarning(lcCUtils) << "saveItem:" << path << "is not a local file";
        fail();
        return;
    }

    if (!target->window()) {
        qCWarning(lcCUtils) << "saveItem: unable to save target" << target << "without a window";
        fail();
        return;
    }

    auto scaledRect = rect;
    const auto scale = target->window()->devicePixelRatio();
    if (rect.isValid() && !qFuzzyCompare(scale + 1.0, 2.0)) {
        scaledRect =
            QRectF(rect.left() * scale, rect.top() * scale, rect.width() * scale, rect.height() * scale).toRect();
    }

    const auto grabResult = target->grabToImage();
    if (!grabResult) {
        qCWarning(lcCUtils) << "saveItem: failed to grab" << target;
        fail();
        return;
    }

    QObject::connect(
        grabResult.data(), &QQuickItemGrabResult::ready, this,
        [grabResult, scaledRect, path, onSaved, onFailed, onGrabbed, this] {
            if (onGrabbed.isCallable())
                onGrabbed.call();
            QtConcurrent::run([image = grabResult->image(), scaledRect, file = path.toLocalFile()] {
                const auto img = scaledRect.isValid() ? image.copy(scaledRect) : image;
                const auto parent = QFileInfo(file).absolutePath();
                return QDir().mkpath(parent) && img.save(file);
            }).then(this, [path, onSaved, onFailed](bool ok) {
                const auto* cb = ok ? &onSaved : &onFailed;
                if (!ok)
                    qCWarning(lcCUtils) << "saveItem: failed to save" << path;

                if (cb->isCallable())
                    cb->call({ path.toLocalFile() });
            });
        },
        Qt::SingleShotConnection);
}

static QImage cutImage(const QImage& image, const QSize& full, const QSize& size) {
    auto whole = image;
    whole.setDevicePixelRatio(1);
    if (whole.size() != full)
        whole = whole.scaled(full, Qt::IgnoreAspectRatio, Qt::SmoothTransformation);
    return whole.copy(QRect(QPoint(0, 0), size));
}

void CUtils::writeImage(const QImage& grabbed, const QSize& full, const QSize& size, const QString& path, int quality,
    const QJSValue& done) {
    QtConcurrent::run([grabbed, full, size, path, quality]() -> bool {
        const auto format = QFileInfo(path).suffix().toLower().toLatin1();
        if (grabbed.isNull() || !QDir().mkpath(QFileInfo(path).absolutePath()))
            return false;
        const auto image = cutImage(grabbed, full, size);
        auto img = image;
        if ((format == "jpg" || format == "jpeg" || format == "bmp") && img.hasAlphaChannel()) {
            img = QImage(image.size(), QImage::Format_RGB32);
            img.fill(Qt::white);
            QPainter painter(&img);
            painter.drawImage(QRect(QPoint(0, 0), img.size()), image);
        }
        // (a link stays one: what it points to is written)
        QSaveFile file(path);
        if (!file.open(QIODevice::WriteOnly))
            return false;
        QImageWriter writer(&file, format);
        if (format != "png")
            writer.setQuality(quality);
        if (!writer.write(img)) {
            qCWarning(lcCUtils) << "writeImage:" << path << writer.errorString();
            return false; // (the old file is untouched)
        }
        return file.commit();
    }).then(this, [done](bool ok) {
        if (done.isCallable())
            done.call({ ok });
    });
}

void CUtils::keepPicture(const QUrl& source, int size, const QString& dir, const QJSValue& done) {
    // The provider's own is asked for here (it may be gone a moment later), the rest is a worker's
    QImage given;
    if (source.scheme() == QStringLiteral("image")) {
        auto* engine = qmlEngine(this);
        auto* base = engine ? engine->imageProvider(source.host()) : nullptr;
        auto* provider = dynamic_cast<QQuickImageProvider*>(base);
        if (provider && provider->imageType() == QQmlImageProviderBase::Image) {
            QSize real;
            given = provider->requestImage(source.toString(QUrl::RemoveScheme | QUrl::RemoveAuthority).mid(1), &real, {});
        }
    }
    const auto file = source.isLocalFile() ? source.toLocalFile() : QString();
    QtConcurrent::run([given, file, size, dir]() -> QString {
        auto image = given;
        if (image.isNull() && !file.isEmpty()) {
            QImageReader reader(file);
            reader.setAutoTransform(true);
            // (a photo isn't unpacked whole for a thumbnail)
            if (const auto full = reader.size(); full.isValid() && std::min(full.width(), full.height()) > size * 2)
                reader.setScaledSize(full.scaled(size * 2, size * 2, Qt::KeepAspectRatioByExpanding));
            image = reader.read();
        }
        if (image.isNull() || size <= 0 || !QDir().mkpath(dir))
            return {};
        // (scaled to fill the square, its middle)
        image = image.scaled(size, size, Qt::KeepAspectRatioByExpanding, Qt::SmoothTransformation);
        image = image.copy((image.width() - size) / 2, (image.height() - size) / 2, size, size).convertToFormat(QImage::Format_RGBA8888);
        QCryptographicHash hash(QCryptographicHash::Sha256);
        hash.addData(QByteArrayView(image.constBits(), image.sizeInBytes()));
        const QString path = dir + u'/' + QString::fromLatin1(hash.result().toHex().first(24)) + QStringLiteral(".png");
        if (QFile::exists(path))
            return path;
        QSaveFile out(path);
        if (!out.open(QIODevice::WriteOnly) || !image.save(&out, "PNG") || !out.commit())
            return {};
        return path;
    }).then(this, [done](const QString& path) {
        if (done.isCallable())
            done.call({ path });
    });
}

bool CUtils::saveImage(const QImage& image, const QSize& full, const QSize& size, const QString& path) {
    return !image.isNull() && cutImage(image, full, size).save(path);
}

QStringList CUtils::imageFormats() {
    QStringList out;
    for (const auto& format : QImageReader::supportedImageFormats())
        out.append(QString::fromLatin1(format).toLower());
    return out;
}

bool CUtils::copyFile(const QUrl& source, const QUrl& target, bool overwrite) {
    if (!source.isLocalFile()) {
        qCWarning(lcCUtils) << "copyFile: source" << source << "is not a local file";
        return false;
    }
    if (!target.isLocalFile()) {
        qCWarning(lcCUtils) << "copyFile: target" << target << "is not a local file";
        return false;
    }

    if (overwrite && QFile::exists(target.toLocalFile()) && !QFile::remove(target.toLocalFile())) {
        qCWarning(lcCUtils) << "copyFile: overwrite was specified but failed to remove" << target.toLocalFile();
        return false;
    }

    return QFile::copy(source.toLocalFile(), target.toLocalFile());
}

bool CUtils::deleteFile(const QUrl& path) {
    if (!path.isLocalFile()) {
        qCWarning(lcCUtils) << "deleteFile: path" << path << "is not a local file";
        return false;
    }

    return QFile::remove(path.toLocalFile());
}

QString CUtils::toLocalFile(const QUrl& url) {
    if (!url.isLocalFile()) {
        qCWarning(lcCUtils) << "toLocalFile: given url is not a local file" << url;
        return {};
    }

    return url.toLocalFile();
}

bool CUtils::fileExists(const QString& path) {
    return !path.isEmpty() && QFileInfo::exists(path);
}

QString CUtils::keyName(const QString& text) {
    if (xkb_keysym_from_name(text.toUtf8().constData(), XKB_KEYSYM_CASE_INSENSITIVE) != XKB_KEY_NoSymbol)
        return text;
    const auto letters = text.toLower().toUcs4();
    if (letters.size() != 1)
        return {};
    const auto sym = xkb_utf32_to_keysym(letters.first());
    char name[64];
    if (sym == XKB_KEY_NoSymbol || xkb_keysym_get_name(sym, name, sizeof(name)) <= 0)
        return {};
    return QString::fromUtf8(name);
}

bool CUtils::hasGameWindow(const QList<int>& pids) {
    char pathBuf[64];
    char envBuf[65536];
    for (const int pid : pids) {
        if (pid <= 0) {
            continue;
        }
        const int len = std::snprintf(pathBuf, sizeof(pathBuf), "/proc/%d/environ", pid);
        if (len <= 0 || static_cast<size_t>(len) >= sizeof(pathBuf)) {
            continue;
        }
        const int fd = ::open(pathBuf, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            continue;
        }
        size_t total = 0;
        while (total < sizeof(envBuf)) {
            const ssize_t n = ::read(fd, envBuf + total, sizeof(envBuf) - total);
            if (n <= 0) {
                break;
            }
            total += static_cast<size_t>(n);
        }
        ::close(fd);
        if (total == 0) {
            continue;
        }

        bool heroicName = false;
        bool heroicRunner = false;
        std::string_view rest(envBuf, total);
        while (!rest.empty()) {
            const size_t nul = rest.find('\0');
            const std::string_view entry = nul == std::string_view::npos ? rest : rest.substr(0, nul);
            rest = nul == std::string_view::npos ? std::string_view{} : rest.substr(nul + 1);
            const size_t eq = entry.find('=');
            if (eq == std::string_view::npos) {
                continue;
            }
            const std::string_view key = entry.substr(0, eq);
            const std::string_view val = entry.substr(eq + 1);
            if (key == "SteamAppId") {
                bool allDigits = !val.empty();
                bool nonZero = false;
                for (const char c : val) {
                    if (c < '0' || c > '9') {
                        allDigits = false;
                        break;
                    }
                    if (c != '0') {
                        nonZero = true;
                    }
                }
                if (allDigits && nonZero) {
                    return true;
                }
            } else if (key == "LUTRIS_GAME_UUID" && !val.empty()) {
                return true;
            } else if (key == "UMU_ID" && val.starts_with("umu-")) {
                return true;
            } else if (key == "FAUGUSID" && !val.empty()) {
                return true;
            } else if (key == "HEROIC_APP_NAME" && !val.empty()) {
                heroicName = true;
            } else if (key == "HEROIC_APP_RUNNER" && !val.empty()) {
                heroicRunner = true;
            }
        }
        if (heroicName && heroicRunner) {
            return true;
        }
    }
    return false;
}

qreal CUtils::clamp(qreal value, qreal min, qreal max) {
    return qBound(min, value, max);
}

QString CUtils::enumToString(QObject* target, const QString& property, const QVariant& value) {
    if (!target) {
        qCWarning(lcCUtils) << "enumToString: a target is required";
        return {};
    }

    const auto* meta = target->metaObject();
    const auto index = meta->indexOfProperty(property.toUtf8().constData());
    if (index < 0) {
        qCWarning(lcCUtils) << "enumToString:" << target << "has no property" << property;
        return {};
    }

    const auto prop = meta->property(index);
    const auto metaEnum = prop.isEnumType() ? prop.enumerator() : util::metaEnumFor(prop.metaType());
    if (!metaEnum.isValid() || metaEnum.is64Bit()) {
        qCWarning(lcCUtils) << "enumToString: property" << property << "of" << target << "is not a supported enum";
        return {};
    }

    const auto val = value.isValid() ? value : prop.read(target);
    const auto* key = util::enumKeyFor(metaEnum, val);
    if (!key) {
        qCWarning(lcCUtils, "enumToString: no enumerator of %s::%s has the value %lld", metaEnum.scope(),
            metaEnum.name(), val.toLongLong());
        return {};
    }

    return QString::fromUtf8(key);
}

namespace {

// DFS over the visual item tree (childItems), returning the first descendant matching the predicate. Unlike
// QObject::findChild, this walks parentItem/childItems relationships so it traverses the QML visual hierarchy.
template <typename Predicate> QQuickItem* findChildDfs(QQuickItem* root, Predicate&& match) {
    const auto children = root->childItems();
    for (QQuickItem* const child : children) {
        if (match(child)) {
            return child;
        }
        if (QQuickItem* const found = findChildDfs(child, match)) {
            return found;
        }
    }
    return nullptr;
}

// DFS over the visual item tree, appending every descendant matching the predicate to out.
template <typename Predicate> void findChildrenDfs(QQuickItem* root, Predicate&& match, QList<QQuickItem*>& out) {
    const auto children = root->childItems();
    for (QQuickItem* const child : children) {
        if (match(child)) {
            out.append(child);
        }
        findChildrenDfs(child, match, out);
    }
}

} // namespace

QQuickItem* CUtils::findChild(QQuickItem* root, const QString& name) {
    if (!root) {
        return nullptr;
    }

    return findChildDfs(root, [&name](const QQuickItem* item) {
        return item->objectName() == name;
    });
}

QList<QQuickItem*> CUtils::findChildren(QQuickItem* root, const QString& name) {
    QList<QQuickItem*> children;
    if (root) {
        findChildrenDfs(
            root,
            [&name](const QQuickItem* item) {
                return item->objectName() == name;
            },
            children);
    }
    return children;
}

QList<QQuickItem*> CUtils::findChildrenMatching(QQuickItem* root, const QString& pattern) {
    QList<QQuickItem*> children;
    if (root) {
        const QRegularExpression re(pattern);
        findChildrenDfs(
            root,
            [&re](const QQuickItem* item) {
                return re.match(item->objectName()).hasMatch();
            },
            children);
    }
    return children;
}

#ifndef CAELESTIA_VERSION
#define CAELESTIA_VERSION ""
#endif

QString CUtils::version() {
    return QStringLiteral(CAELESTIA_VERSION);
}

QString CUtils::qtVersion() {
    return QStringLiteral(QT_VERSION_STR);
}

} // namespace caelestia::shell
