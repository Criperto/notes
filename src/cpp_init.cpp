#include "cpp_init.h"
#include <QtCore/QCoreApplication>
#include <QtCore/QDir>
#include <QtCore/QFile>
#include <QtCore/QFileInfo>
#include <QtCore/QLibraryInfo>
#include <QtCore/QLoggingCategory>
#include <QtCore/QSet>
#include <QtCore/QString>
#include <QtCore/QStringList>
#include <QtGui/QGuiApplication>
#include <QtGui/QSurfaceFormat>
#include <QtQuick/QQuickWindow>
#include <QtQuickControls2/QQuickStyle>

#ifdef __GLIBC__
#include <malloc.h>
#endif
#ifdef Q_OS_UNIX
#include <unistd.h>
#endif

namespace {

void syncFilteredPluginSubdir(const QString &srcSubdir, const QString &dstSubdir, const QSet<QString> &allowedFiles) {
    QDir dstDir(dstSubdir);
    if (!dstDir.exists()) {
        QDir().mkpath(dstSubdir);
    }

    const QFileInfoList existing = dstDir.entryInfoList(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::System);
    for (const QFileInfo &fi : existing) {
        const QString name = fi.fileName();
        const QString expectedTarget = srcSubdir + QLatin1Char('/') + name;
        if (!allowedFiles.contains(name) || !fi.isSymLink() || fi.symLinkTarget() != expectedTarget || !QFileInfo::exists(expectedTarget)) {
            if (fi.isDir() && !fi.isSymLink()) {
                QDir(fi.absoluteFilePath()).removeRecursively();
            } else {
                QFile::remove(fi.absoluteFilePath());
            }
        }
    }

    for (const QString &name : allowedFiles) {
        const QString srcFile = srcSubdir + QLatin1Char('/') + name;
        const QString dstLink = dstSubdir + QLatin1Char('/') + name;
        if (QFileInfo::exists(srcFile) && !QFileInfo::exists(dstLink)) {
            QFile::link(srcFile, dstLink);
        }
    }
}

void configureFilteredQtPlugins() {
    if (!qEnvironmentVariable("FLATPAK_ID").trimmed().isEmpty()
        || !qEnvironmentVariable("APPDIR").trimmed().isEmpty()
        || qEnvironmentVariableIsSet("NOTAS_KEEP_ALL_PLUGINS")) {
        return;
    }

    const QString sysPlugins = QDir::cleanPath(QLibraryInfo::path(QLibraryInfo::PluginsPath));
    if (sysPlugins.isEmpty() || !QDir(sysPlugins).exists()) {
        return;
    }

    QString baseDir = qEnvironmentVariable("XDG_RUNTIME_DIR").trimmed();
#ifdef Q_OS_UNIX
    if (baseDir.isEmpty() || !QFileInfo(baseDir).isDir() || QFileInfo(baseDir).isSymLink()) {
        baseDir = qEnvironmentVariable("XDG_CACHE_HOME").trimmed();
    }
    if (baseDir.isEmpty()) {
        baseDir = QDir::homePath() + QStringLiteral("/.cache");
    }
#endif
    if (baseDir.isEmpty()) {
        return;
    }

    const QString appDir = baseDir + QStringLiteral("/criperto-notes");
    QFileInfo appDirInfo(appDir);
    if (appDirInfo.exists() && appDirInfo.isSymLink()) {
        return;
    }
    if (!appDirInfo.exists() && !QDir().mkpath(appDir)) {
        return;
    }

    const QString mirrorDir = appDir + QStringLiteral("/qt-plugins");
    QFileInfo mirrorInfo(mirrorDir);
    if (mirrorInfo.exists() && mirrorInfo.isSymLink()) {
        return;
    }
    if (!mirrorInfo.exists() && !QDir().mkpath(mirrorDir)) {
        return;
    }

#ifdef Q_OS_UNIX
    QFile::setPermissions(appDir, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);
    QFile::setPermissions(mirrorDir, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);
#endif

    const QSet<QString> allowedImageFormats = {
        QStringLiteral("libqgif.so"),
        QStringLiteral("libqicns.so"),
        QStringLiteral("libqico.so"),
        QStringLiteral("libqjpeg.so"),
        QStringLiteral("libqsvg.so"),
        QStringLiteral("libqwbmp.so"),
        QStringLiteral("libqwebp.so")
    };
    const QSet<QString> allowedPlatformThemes = {
        QStringLiteral("libqxdgdesktopportal.so")
    };

    const QFileInfoList subdirs = QDir(sysPlugins).entryInfoList(QDir::Dirs | QDir::NoDotAndDotDot);
    QSet<QString> validSubdirs;
    for (const QFileInfo &sub : subdirs) {
        const QString name = sub.fileName();
        if (name == QLatin1String("styles")) {
            continue;
        }
        validSubdirs.insert(name);
        const QString srcSub = sub.absoluteFilePath();
        const QString dstSub = mirrorDir + QLatin1Char('/') + name;

        if (name == QLatin1String("imageformats")) {
            syncFilteredPluginSubdir(srcSub, dstSub, allowedImageFormats);
        } else if (name == QLatin1String("platformthemes")) {
            syncFilteredPluginSubdir(srcSub, dstSub, allowedPlatformThemes);
        } else {
            QFileInfo dstFi(dstSub);
            if (dstFi.exists() || dstFi.isSymLink()) {
                if (!dstFi.isSymLink() || dstFi.symLinkTarget() != srcSub) {
                    if (dstFi.isDir() && !dstFi.isSymLink()) {
                        QDir(dstSub).removeRecursively();
                    } else {
                        QFile::remove(dstSub);
                    }
                    QFile::link(srcSub, dstSub);
                }
            } else {
                QFile::link(srcSub, dstSub);
            }
        }
    }

    const QFileInfoList mirrorEntries = QDir(mirrorDir).entryInfoList(QDir::AllEntries | QDir::NoDotAndDotDot | QDir::System);
    for (const QFileInfo &me : mirrorEntries) {
        if (!validSubdirs.contains(me.fileName())) {
            if (me.isDir() && !me.isSymLink()) {
                QDir(me.absoluteFilePath()).removeRecursively();
            } else {
                QFile::remove(me.absoluteFilePath());
            }
        }
    }

    QStringList libPaths;
    libPaths << mirrorDir;

    const QString extraPluginEnv = qEnvironmentVariable("QT_PLUGIN_PATH");
    if (!extraPluginEnv.isEmpty()) {
        const QStringList extraParts = extraPluginEnv.split(QDir::listSeparator(), Qt::SkipEmptyParts);
        for (const QString &p : extraParts) {
            const QString clean = QDir::cleanPath(p);
            if (!clean.isEmpty() && clean != sysPlugins && !libPaths.contains(clean) && QDir(clean).exists()) {
                libPaths << clean;
            }
        }
    }

    QCoreApplication::setLibraryPaths(libPaths);
}

} // namespace

extern "C" void notas_init_qt(void) {
#ifdef __GLIBC__
    // Limitar arenas de malloc antes de que Qt cree su pool de hilos
    mallopt(M_ARENA_MAX, 2);
#endif

    // Preservar tema de estilo del escritorio para Sys::readQtColors() sin cargar Kvantum/qt6ct/QtWidgets
    const QByteArray origStyle = qgetenv("QT_STYLE_OVERRIDE");
    if (!origStyle.isEmpty() && !qEnvironmentVariableIsSet("NOTAS_ORIG_QT_STYLE_OVERRIDE")) {
        qputenv("NOTAS_ORIG_QT_STYLE_OVERRIDE", origStyle);
    }
    qunsetenv("QT_STYLE_OVERRIDE");

    const QByteArray origTheme = qgetenv("QT_QPA_PLATFORMTHEME");
    if (!origTheme.isEmpty()) {
        const QString themeLower = QString::fromLocal8Bit(origTheme).trimmed().toLower();
        if (themeLower == QLatin1String("qt6ct") || themeLower == QLatin1String("qt5ct") || themeLower == QLatin1String("gtk3")) {
            if (!qEnvironmentVariableIsSet("NOTAS_ORIG_QT_QPA_PLATFORMTHEME")) {
                qputenv("NOTAS_ORIG_QT_QPA_PLATFORMTHEME", origTheme);
            }
            qunsetenv("QT_QPA_PLATFORMTHEME");
        }
    }

    configureFilteredQtPlugins();

    QLoggingCategory::setFilterRules(QStringLiteral(
        "qt.qpa.wayland.textinput.warning=false\n"
        "qt.qpa.services.warning=false\n"
    ));
    QQuickStyle::setStyle(QStringLiteral("Basic"));
    QGuiApplication::setDesktopFileName(QStringLiteral("io.github.criperto.notes"));
    QGuiApplication::setApplicationDisplayName(QStringLiteral("Notas"));

    // Habilitar soporte de transparencia y búfer alfa en Wayland/X11
    QQuickWindow::setDefaultAlphaBuffer(true);
    QSurfaceFormat format = QSurfaceFormat::defaultFormat();
    format.setAlphaBufferSize(8);
    QSurfaceFormat::setDefaultFormat(format);
}
