#include "native_bridge.h"
#include "../cpp_init.h"

#include <QCoreApplication>
#include <QGuiApplication>
#include <QFont>
#include <QFontDatabase>
#include <QClipboard>
#include <QMimeData>
#include <QBuffer>
#include <QImage>
#include <QImageReader>
#include <QPainter>
#include <QDirIterator>
#include <QTextStream>
#include <QRegularExpression>
#include <QUrl>
#include <QMouseEvent>
#include <QPalette>
#include <QColor>
#include <QStandardPaths>
#include <QWindow>
#include <QQuickItem>
#include <QQuickWindow>
#include <QQuickImageProvider>
#include <QQmlEngine>
#include <QQmlApplicationEngine>
#include <QQmlNetworkAccessManagerFactory>
#include <QNetworkAccessManager>
#include <QNetworkRequest>
#include <QNetworkReply>
#include <QNetworkDiskCache>
#include <QMutex>
#include <QMutexLocker>
#include <QtQml/qqml.h>
#include <QUuid>
#include <QSet>
#include <QAbstractTextDocumentLayout>
#include <QTextBlock>
#include <QRunnable>
#include <QMetaObject>
#include <cmath>
#include <iostream>
#ifdef __GLIBC__
#include <malloc.h>
#endif

namespace {
QString xdgConfigBaseDir() {
    QString cfg = qEnvironmentVariable("XDG_CONFIG_HOME").trimmed();
    return cfg.isEmpty() ? (QDir::homePath() + QStringLiteral("/.config")) : cfg;
}

QString xdgCacheBaseDir() {
    QString cache = qEnvironmentVariable("XDG_CACHE_HOME").trimmed();
    return cache.isEmpty() ? (QDir::homePath() + QStringLiteral("/.cache")) : cache;
}

QString xdgDataBaseDir() {
    QString data = qEnvironmentVariable("XDG_DATA_HOME").trimmed();
    return data.isEmpty() ? (QDir::homePath() + QStringLiteral("/.local/share")) : data;
}

QString resolveConfigFile(const QString &relPath) {
    QString primary = xdgConfigBaseDir() + QLatin1Char('/') + relPath;
    if (QFile::exists(primary)) return primary;
    return QDir::homePath() + QStringLiteral("/.config/") + relPath;
}

QString resolveCacheFile(const QString &relPath) {
    QString primary = xdgCacheBaseDir() + QLatin1Char('/') + relPath;
    if (QFile::exists(primary)) return primary;
    return QDir::homePath() + QStringLiteral("/.cache/") + relPath;
}

QString resolveQuickshellConfigFile(const QString &fileName) {
    const QStringList candidates = {
        resolveConfigFile(QStringLiteral("cripertoshell/") + fileName),
        resolveConfigFile(QStringLiteral("quickshell/config/") + fileName),
        resolveConfigFile(QStringLiteral("quickshell/CripertoShell/config/") + fileName)
    };
    for (const QString &cand : candidates) {
        if (QFile::exists(cand)) return cand;
    }
    return candidates.first();
}

QString quickshellConfigRootLabel() {
    const QStringList checkFiles = {
        QStringLiteral("general.conf"),
        QStringLiteral("theme.conf"),
        QStringLiteral("notes.conf"),
        QStringLiteral("font.conf"),
        QStringLiteral("i18n.conf")
    };
    for (const QString &fn : checkFiles) {
        if (QFile::exists(resolveConfigFile(QStringLiteral("cripertoshell/") + fn))) {
            return QStringLiteral("~/.config/cripertoshell");
        }
    }
    for (const QString &fn : checkFiles) {
        if (QFile::exists(resolveConfigFile(QStringLiteral("quickshell/CripertoShell/config/") + fn))) {
            return QStringLiteral("~/.config/quickshell/CripertoShell/config");
        }
    }
    return QStringLiteral("~/.config/quickshell");
}

bool hasAnyQuickshellConfigFiles() {
    return QFile::exists(resolveQuickshellConfigFile(QStringLiteral("general.conf")))
        || QFile::exists(resolveQuickshellConfigFile(QStringLiteral("theme.conf")))
        || QFile::exists(resolveQuickshellConfigFile(QStringLiteral("notes.conf")))
        || QFile::exists(resolveQuickshellConfigFile(QStringLiteral("font.conf")));
}

bool isInFlatpak() {
    return !qEnvironmentVariable("FLATPAK_ID").trimmed().isEmpty();
}

QString ipcRuntimeBaseDir() {
    QString runtimeDir = QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation);
    if (runtimeDir.isEmpty()) runtimeDir = QDir::tempPath();
    QString flatpakId = qEnvironmentVariable("FLATPAK_ID").trimmed();
    if (!flatpakId.isEmpty()) {
        QString flatpakDir = runtimeDir + QStringLiteral("/app/") + flatpakId;
        QDir().mkpath(flatpakDir);
        return flatpakDir;
    }
    return runtimeDir;
}

bool isIpcInstanceAlive(const QString &stem, const QString &sockPath) {
    if (isInFlatpak()) {
        QLocalSocket probe;
        probe.connectToServer(sockPath);
        if (probe.waitForConnected(40)) {
            probe.disconnectFromServer();
            return true;
        }
        return false;
    }
    qint64 pid = stem.section(QLatin1Char('-'), 0, 0).toLongLong();
    return pid > 0 && QFile::exists(QStringLiteral("/proc/") + QString::number(pid));
}
} // namespace

// ═════════════════════════════════════════════════════════════════════════════
// 1. SplitParser & StdioCollector Implementation
// ═════════════════════════════════════════════════════════════════════════════

SplitParser::SplitParser(QObject *parent)
    : QObject(parent)
{
}

void SplitParser::setSplitMarker(const QString &marker) {
    if (m_splitMarker == marker) return;
    m_splitMarker = marker;
    emit splitMarkerChanged();
}

void SplitParser::pushData(const QByteArray &data) {
    if (data.isEmpty()) return;

    if (m_splitMarker.isEmpty()) {
        emit read(QString::fromUtf8(data));
        return;
    }

    m_buffer.append(data);
    QByteArray markerBytes = m_splitMarker.toUtf8();
    int idx = -1;
    while (!m_buffer.isEmpty() && (idx = m_buffer.indexOf(markerBytes)) != -1) {
        QByteArray chunk = m_buffer.left(idx);
        m_buffer.remove(0, idx + markerBytes.size());
        emit read(QString::fromUtf8(chunk));
    }
}

void SplitParser::flush() {
    if (!m_buffer.isEmpty()) {
        emit read(QString::fromUtf8(m_buffer));
        m_buffer.clear();
    }
}

void SplitParser::reset() {
    m_buffer.clear();
}

StdioCollector::StdioCollector(QObject *parent)
    : SplitParser(parent)
{
}

void StdioCollector::pushData(const QByteArray &data) {
    if (!data.isEmpty()) {
        m_collected.append(data);
    }
}

void StdioCollector::flush() {
    QString nextText = QString::fromUtf8(m_collected);
    m_collected.clear();
    if (m_text != nextText) {
        m_text = nextText;
        emit textChanged();
    }
    emit streamFinished();
}

void StdioCollector::reset() {
    m_collected.clear();
}

// ═════════════════════════════════════════════════════════════════════════════
// 2. Process Implementation
// ═════════════════════════════════════════════════════════════════════════════

Process::Process(QObject *parent)
    : QObject(parent)
{
}

Process::~Process() {
    stopProcess();
}

void Process::setCommand(const QStringList &cmd) {
    if (m_command == cmd) return;
    m_command = cmd;
    emit commandChanged();
    if (m_running) {
        startProcess();
    }
}

void Process::setRunning(bool r) {
    if (m_running == r) return;
    m_running = r;
    emit runningChanged();
    if (m_running) {
        startProcess();
    } else {
        stopProcess();
    }
}

void Process::setStdinEnabled(bool e) {
    if (m_stdinEnabled == e) return;
    m_stdinEnabled = e;
    emit stdinEnabledChanged();
    if (!m_stdinEnabled && m_process && m_process->state() == QProcess::Running) {
        m_process->closeWriteChannel();
    }
}

void Process::write(const QString &data) {
    if (m_process && m_process->state() == QProcess::Running) {
        m_process->write(data.toUtf8());
        if (!m_stdinEnabled) {
            m_process->closeWriteChannel();
        }
    }
}

void Process::setStdoutParser(SplitParser *p) {
    if (m_stdout == p) return;
    m_stdout = p;
    emit stdoutParserChanged();
}

void Process::setStderrParser(SplitParser *p) {
    if (m_stderr == p) return;
    m_stderr = p;
    emit stderrParserChanged();
}

void Process::exec(const QStringList &args) {
    if (!args.isEmpty()) {
        m_command = args;
        emit commandChanged();
    }
    setRunning(true);
}

void Process::startProcess() {
    stopProcess();

    if (m_stdout) m_stdout->reset();
    if (m_stderr) m_stderr->reset();

    if (m_command.isEmpty()) {
        m_running = false;
        emit runningChanged();
        return;
    }

    m_process = new QProcess(this);
    QString prog = m_command.first();
    QStringList args = m_command.mid(1);

    connect(m_process, &QProcess::started, this, &Process::started);
    connect(m_process, &QProcess::readyReadStandardOutput, this, &Process::onReadyReadStdout);
    connect(m_process, &QProcess::readyReadStandardError, this, &Process::onReadyReadStderr);
    connect(m_process, QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
            this, &Process::onProcessFinished);
    connect(m_process, &QProcess::errorOccurred, this, &Process::onProcessError);

    m_process->start(prog, args);
}

void Process::stopProcess() {
    if (m_process) {
        m_process->disconnect(this);
        if (m_process->state() != QProcess::NotRunning) {
            m_process->terminate();
            if (!m_process->waitForFinished(300)) {
                m_process->kill();
                m_process->waitForFinished(100);
            }
        }
        m_process->deleteLater();
        m_process = nullptr;
    }
}

void Process::onReadyReadStdout() {
    if (!m_process) return;
    QByteArray data = m_process->readAllStandardOutput();
    if (m_stdout && !data.isEmpty()) {
        m_stdout->pushData(data);
    }
}

void Process::onReadyReadStderr() {
    if (!m_process) return;
    QByteArray data = m_process->readAllStandardError();
    if (m_stderr && !data.isEmpty()) {
        m_stderr->pushData(data);
    }
}

void Process::onProcessFinished(int exitCode, QProcess::ExitStatus /*exitStatus*/) {
    if (m_process) {
        onReadyReadStdout();
        onReadyReadStderr();
    }
    if (m_stdout) {
        m_stdout->flush();
    }
    if (m_stderr) {
        m_stderr->flush();
    }
    if (m_running) {
        m_running = false;
        emit runningChanged();
    }
    emit exited(exitCode);
}

void Process::onProcessError(QProcess::ProcessError error) {
    if (error == QProcess::FailedToStart && m_running) {
        m_running = false;
        emit runningChanged();
        emit exited(-1);
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// 3. FileView Implementation
// ═════════════════════════════════════════════════════════════════════════════

FileView::FileView(QObject *parent)
    : QObject(parent)
{
    m_reloadTimer = new QTimer(this);
    m_reloadTimer->setSingleShot(true);
    m_reloadTimer->setInterval(50);
    connect(m_reloadTimer, &QTimer::timeout, this, &FileView::performScheduledReload);
}

FileView::~FileView() {
}

void FileView::setPath(const QString &p) {
    if (m_path == p) return;
    bool wasLoaded = m_loaded;
    m_path = p;
    m_canonicalPath.clear();
    m_loaded = false;
    m_text.clear();
    m_lastModified = QDateTime();
    m_emptyRetryPending = false;
    if (m_reloadTimer) m_reloadTimer->stop();
    emit pathChanged();
    if (wasLoaded) emit loadedChanged();
    updateWatcher();
    if (m_preload && !m_path.isEmpty()) {
        readFile();
    }
}

void FileView::setPreload(bool v) {
    if (m_preload == v) return;
    m_preload = v;
    emit preloadChanged();
    if (m_preload && !m_loaded && !m_path.isEmpty()) {
        readFile();
    }
}

void FileView::setWatchChanges(bool v) {
    if (m_watchChanges == v) return;
    m_watchChanges = v;
    emit watchChangesChanged();
    updateWatcher();
}

void FileView::setAtomicWrites(bool v) {
    if (m_atomicWrites == v) return;
    m_atomicWrites = v;
    emit atomicWritesChanged();
}

void FileView::setPrintErrors(bool v) {
    if (m_printErrors == v) return;
    m_printErrors = v;
    emit printErrorsChanged();
}

void FileView::setText(const QString &content) {
    if (m_text == content && m_loaded && QFileInfo::exists(m_path)) {
        emit saved();
        return;
    }
    writeFile(content);
}

void FileView::reload() {
    readFile();
}

void FileView::updateWatcher() {
    if (!m_watchChanges || m_path.isEmpty()) {
        if (m_watcher) {
            const QStringList files = m_watcher->files();
            if (!files.isEmpty()) m_watcher->removePaths(files);
            const QStringList dirs = m_watcher->directories();
            if (!dirs.isEmpty()) m_watcher->removePaths(dirs);
        }
        m_canonicalPath.clear();
        return;
    }

    if (!m_watcher) {
        m_watcher = new QFileSystemWatcher(this);
        connect(m_watcher, &QFileSystemWatcher::fileChanged, this, &FileView::onFileSystemChanged);
        connect(m_watcher, &QFileSystemWatcher::directoryChanged, this, &FileView::onFileSystemChanged);
    }

    const QStringList files = m_watcher->files();
    if (!files.isEmpty()) {
        m_watcher->removePaths(files);
    }
    const QStringList dirs = m_watcher->directories();
    if (!dirs.isEmpty()) {
        m_watcher->removePaths(dirs);
    }

    QFileInfo fi(m_path);
    if (fi.exists()) {
        m_watcher->addPath(m_path);
    }
    QString parentDir = fi.absolutePath();
    if (!parentDir.isEmpty()) {
        if (QDir(parentDir).exists()) {
            m_watcher->addPath(parentDir);
        } else {
            QString grandParentDir = QFileInfo(parentDir).absolutePath();
            if (!grandParentDir.isEmpty() && QDir(grandParentDir).exists()) {
                m_watcher->addPath(grandParentDir);
            }
        }
    }
    QString canon = fi.canonicalFilePath();
    if (!canon.isEmpty() && canon != m_path) {
        m_canonicalPath = canon;
        if (QFileInfo::exists(canon) && !m_watcher->files().contains(canon)) {
            m_watcher->addPath(canon);
        }
        QString canonDir = QFileInfo(canon).absolutePath();
        if (!canonDir.isEmpty() && canonDir != parentDir && QDir(canonDir).exists() && !m_watcher->directories().contains(canonDir)) {
            m_watcher->addPath(canonDir);
        }
    } else {
        m_canonicalPath.clear();
    }
}

bool FileView::readFile() {
    if (m_path.isEmpty() || !QFile::exists(m_path)) {
        m_loaded = false;
        emit loadedChanged();
        emit loadFailed(QStringLiteral("Archivo no existe"));
        return false;
    }

    QFile file(m_path);
    if (!file.open(QIODevice::ReadOnly | QIODevice::Text)) {
        if (m_printErrors) {
            std::cerr << "[FileView] Error abriendo " << m_path.toStdString() << ": " << file.errorString().toStdString() << "\n";
        }
        emit loadFailed(file.errorString());
        return false;
    }

    QTextStream in(&file);
    QString content = in.readAll();
    file.close();

    m_lastModified = QFileInfo(m_path).lastModified();
    m_text = content;
    m_loaded = true;

    emit loadedChanged();
    emit loaded();
    return true;
}

bool FileView::writeFile(const QString &content) {
    if (m_path.isEmpty()) {
        emit saveFailed(QStringLiteral("Ruta vacía"));
        return false;
    }

    m_isInternalSave = true;

    QFileInfo fi(m_path);
    QDir dir = fi.dir();
    if (!dir.exists()) {
        dir.mkpath(QStringLiteral("."));
    }

    bool success = false;
    if (m_atomicWrites) {
        QSaveFile file(m_path);
        if (file.open(QIODevice::WriteOnly | QIODevice::Text)) {
            QTextStream out(&file);
            out << content;
            out.flush();
            success = file.commit();
        }
    } else {
        QFile file(m_path);
        if (file.open(QIODevice::WriteOnly | QIODevice::Text)) {
            QTextStream out(&file);
            out << content;
            out.flush();
            file.close();
            success = true;
        }
    }

    if (success) {
        m_text = content;
        m_loaded = true;
        m_lastModified = QFileInfo(m_path).lastModified();
        m_lastInternalSaveMs = QDateTime::currentMSecsSinceEpoch();
        updateWatcher();
        emit loadedChanged();
        emit saved();
    } else {
        if (m_printErrors) {
            std::cerr << "[FileView] Error guardando " << m_path.toStdString() << "\n";
        }
        emit saveFailed(QStringLiteral("Error al escribir archivo"));
    }

    m_isInternalSave = false;
    return success;
}

void FileView::onFileSystemChanged(const QString &changedPath) {
    Q_UNUSED(changedPath);
    if (m_isInternalSave || m_path.isEmpty() || !m_watchChanges) return;
    // Ventana de supresión de 350ms para ignorar eventos disparados por nuestro propio guardado
    if (m_lastInternalSaveMs > 0 && (QDateTime::currentMSecsSinceEpoch() - m_lastInternalSaveMs < 350)) {
        return;
    }
    if (m_reloadTimer) {
        m_reloadTimer->start();
    } else {
        performScheduledReload();
    }
}

void FileView::performScheduledReload() {
    if (m_isInternalSave || m_path.isEmpty() || !m_watchChanges) return;
    if (m_lastInternalSaveMs > 0 && (QDateTime::currentMSecsSinceEpoch() - m_lastInternalSaveMs < 350)) {
        return;
    }

    QFileInfo fi(m_path);
    updateWatcher();
    if (!fi.exists()) return;

    // Evitar falso cambio durante truncado no atómico (O_TRUNC previo a escribir)
    if (fi.size() == 0 && !m_text.isEmpty() && !m_emptyRetryPending) {
        m_emptyRetryPending = true;
        QTimer::singleShot(80, this, &FileView::performScheduledReload);
        return;
    }
    m_emptyRetryPending = false;

    QString oldText = m_text;
    bool wasLoaded = m_loaded;
    if (readFile()) {
        if (!wasLoaded || m_text != oldText) {
            emit fileChanged();
        }
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// 4. Sys Implementation
// ═════════════════════════════════════════════════════════════════════════════

Sys *Sys::s_instance = nullptr;

Sys *Sys::instance() {
    return s_instance;
}

namespace {
struct QtThemeDiscovery {
    QString qtStyle;
    QString colorSchemePath;
    bool customPalette = false;
    QString kvTheme;
    QString activeKvConfig;
};

QString expandConfigPath(QString raw, const QString &qtctSubdir) {
    QString s = raw.trimmed();
    if (s.isEmpty()) return QString();
    const QString home = QDir::homePath();
    if (s.startsWith(QStringLiteral("~/"))) {
        s = home + s.mid(1);
    } else if (s.contains(QStringLiteral("$HOME"))) {
        s.replace(QStringLiteral("$HOME"), home);
    }
    if (s.contains(QStringLiteral("$XDG_CONFIG_HOME"))) {
        s.replace(QStringLiteral("$XDG_CONFIG_HOME"), xdgConfigBaseDir());
    }
    if (!s.contains(QLatin1Char('/'))) {
        const QStringList candidates = {
            resolveConfigFile(qtctSubdir + QStringLiteral("/colors/") + s),
            resolveConfigFile(QStringLiteral("qt6ct/colors/") + s),
            resolveConfigFile(QStringLiteral("qt5ct/colors/") + s),
            QStringLiteral("/usr/share/qt6ct/colors/") + s,
            QStringLiteral("/usr/share/qt5ct/colors/") + s
        };
        for (const QString &c : candidates) {
            if (QFileInfo::exists(c)) return c;
        }
    }
    return s;
}

QtThemeDiscovery discoverQtThemeConfig() {
    QtThemeDiscovery info;
    auto parseQtct = [&](const QString &relPath, const QString &subdir) {
        QFile f(resolveConfigFile(relPath));
        if (!f.open(QIODevice::ReadOnly | QIODevice::Text)) return false;
        QTextStream in(&f);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.startsWith(QStringLiteral("style="))) {
                QString val = line.mid(6).trimmed();
                if (info.qtStyle.isEmpty() && !val.isEmpty()) info.qtStyle = val;
            } else if (line.startsWith(QStringLiteral("color_scheme_path="))) {
                QString val = expandConfigPath(line.mid(18), subdir);
                if (info.colorSchemePath.isEmpty() && !val.isEmpty()) info.colorSchemePath = val;
            } else if (line.startsWith(QStringLiteral("custom_palette="))) {
                info.customPalette = (line.mid(15).trimmed().compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
            }
        }
        return true;
    };

    if (!parseQtct(QStringLiteral("qt6ct/qt6ct.conf"), QStringLiteral("qt6ct"))) {
        parseQtct(QStringLiteral("qt5ct/qt5ct.conf"), QStringLiteral("qt5ct"));
    }

    info.kvTheme = QString::fromLocal8Bit(qgetenv("KVANTUM_THEME")).trimmed();
    QFile kvMain(resolveConfigFile(QStringLiteral("Kvantum/kvantum.kvconfig")));
    if (kvMain.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&kvMain);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.startsWith(QStringLiteral("theme="))) {
                QString t = line.mid(6).trimmed();
                if (!t.isEmpty()) info.kvTheme = t;
                break;
            }
        }
    }

    if (!info.kvTheme.isEmpty()) {
        QString baseTheme = info.kvTheme;
        if (baseTheme.endsWith(QLatin1Char('#'))) baseTheme.chop(1);
        const QStringList kvPaths = {
            resolveConfigFile(QStringLiteral("Kvantum/") + info.kvTheme + QLatin1Char('/') + info.kvTheme + QStringLiteral(".kvconfig")),
            resolveConfigFile(QStringLiteral("Kvantum/") + baseTheme + QLatin1Char('/') + info.kvTheme + QStringLiteral(".kvconfig")),
            QStringLiteral("/usr/share/Kvantum/") + info.kvTheme + QLatin1Char('/') + info.kvTheme + QStringLiteral(".kvconfig"),
            QStringLiteral("/usr/share/Kvantum/") + baseTheme + QLatin1Char('/') + info.kvTheme + QStringLiteral(".kvconfig")
        };
        for (const QString &kp : kvPaths) {
            if (QFileInfo::exists(kp)) {
                info.activeKvConfig = kp;
                break;
            }
        }
    }
    return info;
}

void collectWatchPath(QSet<QString> &targets, const QString &path, const QString &configRoot) {
    if (path.isEmpty()) return;
    QFileInfo fi(path);
    if (!fi.exists() && !fi.isSymLink()) return;

    if (fi.exists()) {
        targets.insert(path);
    }
    if (fi.isSymLink()) {
        QString sym = fi.symLinkTarget();
        if (!sym.isEmpty() && QFileInfo::exists(sym)) {
            targets.insert(sym);
            QString symDir = QFileInfo(sym).absolutePath();
            if (!symDir.isEmpty() && symDir != configRoot && symDir != QDir::homePath() && QDir(symDir).exists()) {
                targets.insert(symDir);
            }
        }
    }
    QString canon = fi.canonicalFilePath();
    if (!canon.isEmpty() && canon != path && QFileInfo::exists(canon)) {
        targets.insert(canon);
        QString canonDir = QFileInfo(canon).absolutePath();
        if (!canonDir.isEmpty() && canonDir != configRoot && canonDir != QDir::homePath() && QDir(canonDir).exists()) {
            targets.insert(canonDir);
        }
    }
    if (fi.isFile()) {
        QString dir = fi.absolutePath();
        if (!dir.isEmpty() && dir != configRoot && dir != QDir::homePath() && QDir(dir).exists()) {
            targets.insert(dir);
        }
    }
}
} // namespace

Sys::Sys(QObject *parent)
    : QObject(parent)
{
    s_instance = this;
    m_initialAction = QString::fromLocal8Bit(qgetenv("NOTAS_INITIAL_ACTION"));
    m_initialTarget = QString::fromLocal8Bit(qgetenv("NOTAS_INITIAL_TARGET"));

    m_qtThemeDebounceTimer = new QTimer(this);
    m_qtThemeDebounceTimer->setSingleShot(true);
    m_qtThemeDebounceTimer->setInterval(100);
    connect(m_qtThemeDebounceTimer, &QTimer::timeout, this, [this]() {
        setupQtThemeWatcher();
        refreshQtColors();
        invalidateFontCache();
        emit systemFontChanged();
    });

    if (QGuiApplication::clipboard()) {
        connect(QGuiApplication::clipboard(), &QClipboard::dataChanged, this, &Sys::clipboardTextChanged);
    }

    if (auto *app = QGuiApplication::instance()) {
        app->installEventFilter(this);
    }

    m_qtColors = readQtColors();
    setupQtThemeWatcher();
    startIpcServer();

    QGuiApplication::setFont(QFont(systemFontFamily()));
    printStartupDiagnostics();
}

Sys::~Sys() {
    if (s_instance == this) {
        s_instance = nullptr;
    }
    if (m_ipcServer) {
        m_ipcServer->close();
        delete m_ipcServer;
        m_ipcServer = nullptr;
    }
    if (!m_currentInstanceSockPath.isEmpty()) {
        QFile::remove(m_currentInstanceSockPath);
    }
    if (!m_currentInstanceJsonPath.isEmpty()) {
        QFile::remove(m_currentInstanceJsonPath);
    }
    QString runtimeDir = ipcRuntimeBaseDir();
    QString defaultSock = runtimeDir + QStringLiteral("/criperto-notes.sock");
    QFileInfo defaultFi(defaultSock);
    if (defaultFi.isSymLink()) {
        if (defaultFi.symLinkTarget() == m_currentInstanceSockPath || !QFile::exists(defaultFi.symLinkTarget())) {
            QFile::remove(defaultSock);
        }
    }
    QString legacySock = runtimeDir + QStringLiteral("/notas.sock");
    QFileInfo legacyFi(legacySock);
    if (legacyFi.isSymLink()) {
        if (legacyFi.symLinkTarget() == m_currentInstanceSockPath || !QFile::exists(legacyFi.symLinkTarget())) {
            QFile::remove(legacySock);
        }
    }
}

bool Sys::eventFilter(QObject *watched, QEvent *event) {
    if (event->type() == QEvent::MouseButtonPress) {
        auto *me = static_cast<QMouseEvent*>(event);
        QPointF p = me->scenePosition();
        if (p != m_lastMousePos) {
            m_lastMousePos = p;
            emit lastMousePosChanged();
        }
    } else if (event->type() == QEvent::ApplicationPaletteChange) {
        refreshQtColors();
        if (m_qtThemeDebounceTimer) m_qtThemeDebounceTimer->start();
    } else if (event->type() == QEvent::ApplicationFontChange) {
        invalidateFontCache();
        emit systemFontChanged();
    }
    return QObject::eventFilter(watched, event);
}

void Sys::setupQtThemeWatcher() {
    if (!m_qtThemeWatcher) {
        m_qtThemeWatcher = new QFileSystemWatcher(this);
        connect(m_qtThemeWatcher, &QFileSystemWatcher::fileChanged, this, &Sys::onQtThemeFileChanged);
        connect(m_qtThemeWatcher, &QFileSystemWatcher::directoryChanged, this, &Sys::onQtThemeFileChanged);
    }
    const QStringList existing = m_qtThemeWatcher->files() + m_qtThemeWatcher->directories();
    if (!existing.isEmpty()) {
        m_qtThemeWatcher->removePaths(existing);
    }

    const QString cfgRoot = xdgConfigBaseDir();
    const QtThemeDiscovery info = discoverQtThemeConfig();

    QSet<QString> watchSet;
    const QStringList candidates = {
        resolveConfigFile(QStringLiteral("qt6ct/qt6ct.conf")),
        resolveConfigFile(QStringLiteral("qt6ct/style-colors.conf")),
        resolveConfigFile(QStringLiteral("qt5ct/qt5ct.conf")),
        resolveConfigFile(QStringLiteral("qt5ct/style-colors.conf")),
        resolveConfigFile(QStringLiteral("Kvantum/kvantum.kvconfig")),
        resolveConfigFile(QStringLiteral("Kvantum/pywal/pywal.kvconfig")),
        resolveConfigFile(QStringLiteral("kdeglobals")),
        resolveQuickshellConfigFile(QStringLiteral("font.conf")),
        info.colorSchemePath,
        info.activeKvConfig,
        resolveConfigFile(QStringLiteral("qt6ct")),
        resolveConfigFile(QStringLiteral("qt6ct/colors")),
        resolveConfigFile(QStringLiteral("qt5ct")),
        resolveConfigFile(QStringLiteral("qt5ct/colors")),
        resolveConfigFile(QStringLiteral("Kvantum"))
    };
    for (const QString &p : candidates) {
        collectWatchPath(watchSet, p, cfgRoot);
    }
    for (const QString &p : std::as_const(watchSet)) {
        m_qtThemeWatcher->addPath(p);
    }
}

void Sys::onQtThemeFileChanged() {
    if (m_qtThemeDebounceTimer) {
        m_qtThemeDebounceTimer->start();
    }
}

void Sys::refreshQtColors() {
    QJsonObject next = readQtColors();
    if (next != m_qtColors) {
        m_qtColors = next;
        emit qtColorsChanged();
    }
}

static QColor parseConfigColor(const QString &raw) {
    QString s = raw.trimmed();
    if (s.isEmpty()) return QColor();
    if (s.startsWith('#')) {
        if (s.length() == 9) {
            // #AARRGGBB -> #RRGGBB
            QColor c(QStringLiteral("#") + s.mid(3));
            if (c.isValid()) return c;
        }
        QColor c(s);
        if (c.isValid()) return c;
    }
    const QStringList rgb = s.split(',');
    if (rgb.size() >= 3) {
        bool okR = false, okG = false, okB = false;
        int r = rgb[0].trimmed().toInt(&okR);
        int g = rgb[1].trimmed().toInt(&okG);
        int b = rgb[2].trimmed().toInt(&okB);
        if (okR && okG && okB) {
            return QColor(qBound(0, r, 255), qBound(0, g, 255), qBound(0, b, 255));
        }
    }
    return QColor();
}

QJsonObject Sys::readQtColors() const {
    QPalette pal = QGuiApplication::palette();
    QColor bg = pal.color(QPalette::Window);
    QColor surface = pal.color(QPalette::Base);
    QColor altBase = pal.color(QPalette::AlternateBase);
    QColor fg = pal.color(QPalette::WindowText);
    QColor txt = pal.color(QPalette::Text);
    QColor btn = pal.color(QPalette::Button);
    QColor accent = pal.color(QPalette::Highlight);
    QColor link = pal.color(QPalette::Link);
    QColor mid = pal.color(QPalette::Mid);

    const QtThemeDiscovery info = discoverQtThemeConfig();
    const QString qt6ctStyle = info.qtStyle;
    const QString colorSchemePath = info.colorSchemePath;
    const bool customPalette = info.customPalette;

    if (customPalette && !colorSchemePath.isEmpty() && QFile::exists(colorSchemePath)) {
        QFile csFile(colorSchemePath);
        if (csFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
            QTextStream in(&csFile);
            while (!in.atEnd()) {
                QString line = in.readLine().trimmed();
                if (line.startsWith(QStringLiteral("active_colors="))) {
                    const QStringList cols = line.mid(14).split(',');
                    auto getRole = [&](int idx) -> QColor {
                        return (idx >= 0 && idx < cols.size()) ? parseConfigColor(cols[idx]) : QColor();
                    };
                    if (QColor c = getRole(0); c.isValid()) fg = c;
                    if (QColor c = getRole(1); c.isValid()) btn = c;
                    if (QColor c = getRole(5); c.isValid()) mid = c;
                    if (QColor c = getRole(6); c.isValid()) txt = c;
                    if (QColor c = getRole(9); c.isValid()) surface = c;
                    if (QColor c = getRole(10); c.isValid()) bg = c;
                    if (QColor c = getRole(12); c.isValid()) accent = c;
                    if (QColor c = getRole(14); c.isValid()) link = c;
                    if (QColor c = getRole(16); c.isValid()) altBase = c;
                    break;
                }
            }
            csFile.close();
        }
    }

    QString styleOverride = QString::fromLocal8Bit(qgetenv("QT_STYLE_OVERRIDE"));
    if (styleOverride.isEmpty()) {
        styleOverride = QString::fromLocal8Bit(qgetenv("NOTAS_ORIG_QT_STYLE_OVERRIDE"));
    }
    const bool usesKvantum = qt6ctStyle.compare(QStringLiteral("kvantum"), Qt::CaseInsensitive) == 0
                          || styleOverride.contains(QStringLiteral("kvantum"), Qt::CaseInsensitive);

    if (usesKvantum) {
        if (!info.activeKvConfig.isEmpty() && QFile::exists(info.activeKvConfig)) {
            QFile kf(info.activeKvConfig);
            if (kf.open(QIODevice::ReadOnly | QIODevice::Text)) {
                QTextStream in(&kf);
                QString section;
                while (!in.atEnd()) {
                    QString line = in.readLine().trimmed();
                    if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
                    if (line.startsWith('[') && line.endsWith(']')) {
                        section = line.mid(1, line.length() - 2);
                        continue;
                    }
                    if (section != QStringLiteral("GeneralColors")) continue;
                    int eq = line.indexOf('=');
                    if (eq == -1) continue;
                    QString k = line.left(eq).trimmed();
                    QColor c = parseConfigColor(line.mid(eq + 1));
                    if (!c.isValid()) continue;
                    if (k == QStringLiteral("window.color")) bg = c;
                    else if (k == QStringLiteral("base.color")) surface = c;
                    else if (k == QStringLiteral("alt.base.color")) altBase = c;
                    else if (k == QStringLiteral("button.color")) btn = c;
                    else if (k == QStringLiteral("highlight.color")) accent = c;
                    else if (k == QStringLiteral("text.color")) txt = c;
                    else if (k == QStringLiteral("window.text.color")) fg = c;
                    else if (k == QStringLiteral("link.color")) link = c;
                    else if (k == QStringLiteral("disabled.text.color")) mid = c;
                }
                kf.close();
            }
        }
    } else if (!customPalette) {
        const QString kdePath = resolveConfigFile(QStringLiteral("kdeglobals"));
        if (QFile::exists(kdePath)) {
            QFile kdeFile(kdePath);
            if (kdeFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
                QTextStream in(&kdeFile);
                QString section;
                while (!in.atEnd()) {
                    QString line = in.readLine().trimmed();
                    if (line.isEmpty() || line.startsWith('#')) continue;
                    if (line.startsWith('[') && line.endsWith(']')) {
                        section = line.mid(1, line.length() - 2);
                        continue;
                    }
                    int eq = line.indexOf('=');
                    if (eq == -1) continue;
                    QString k = line.left(eq).trimmed();
                    QColor c = parseConfigColor(line.mid(eq + 1));
                    if (!c.isValid()) continue;
                    if (section == QStringLiteral("Colors:Window")) {
                        if (k == QStringLiteral("BackgroundNormal")) bg = c;
                        else if (k == QStringLiteral("ForegroundNormal")) fg = c;
                    } else if (section == QStringLiteral("Colors:View")) {
                        if (k == QStringLiteral("BackgroundNormal")) surface = c;
                        else if (k == QStringLiteral("ForegroundNormal")) txt = c;
                        else if (k == QStringLiteral("ForegroundLink")) link = c;
                    } else if (section == QStringLiteral("Colors:Button")) {
                        if (k == QStringLiteral("BackgroundNormal")) btn = c;
                    } else if (section == QStringLiteral("Colors:Selection")) {
                        if (k == QStringLiteral("BackgroundNormal")) accent = c;
                    }
                }
                kdeFile.close();
            }
        }
    }

    if ((!accent.isValid() || accent == bg) && link.isValid() && link != bg) {
        accent = link;
    }

    auto hex = [](const QColor &c) -> QString {
        return c.isValid() ? c.name(QColor::HexRgb) : QStringLiteral("#000000");
    };
    auto shiftHue = [](const QColor &base, qreal dh, qreal satMul, qreal valShift) -> QColor {
        float h = 0.0f, s = 0.0f, v = 0.0f, a = 1.0f;
        base.getHsvF(&h, &s, &v, &a);
        if (h < 0.0f) {
            return QColor::fromHsvF(0.0f, 0.0f, qBound(0.0f, v + float(valShift), 1.0f));
        }
        float nh = std::fmod(h + float(dh) + 1.0f, 1.0f);
        float ns = qBound(0.0f, s * float(satMul), 1.0f);
        float nv = qBound(0.0f, v + float(valShift), 1.0f);
        return QColor::fromHsvF(nh, ns, nv);
    };

    QColor c2 = (link.isValid() && link != accent) ? link : shiftHue(accent, 0.03, 0.9, 0.04);
    QColor c3 = shiftHue(accent, -0.04, 0.85, 0.06);
    QColor c4 = shiftHue(accent, 0.06, 0.75, 0.04);
    QColor c5 = (btn.isValid() && btn != bg) ? btn : shiftHue(accent, -0.06, 0.7, 0.05);
    QColor c6 = shiftHue(accent, 0.09, 0.65, 0.06);

    QJsonObject special;
    special[QStringLiteral("background")] = hex(bg);
    special[QStringLiteral("foreground")] = hex(fg);
    special[QStringLiteral("cursor")] = hex(txt);

    QJsonObject colors;
    colors[QStringLiteral("color0")] = hex(surface.isValid() ? surface : bg);
    colors[QStringLiteral("color1")] = hex(accent);
    colors[QStringLiteral("color2")] = hex(c2);
    colors[QStringLiteral("color3")] = hex(c3);
    colors[QStringLiteral("color4")] = hex(c4);
    colors[QStringLiteral("color5")] = hex(c5);
    colors[QStringLiteral("color6")] = hex(c6);
    colors[QStringLiteral("color7")] = hex(fg);
    colors[QStringLiteral("color8")] = hex(mid.isValid() ? mid : altBase);
    colors[QStringLiteral("color9")] = hex(shiftHue(accent, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color10")] = hex(shiftHue(c2, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color11")] = hex(shiftHue(c3, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color12")] = hex(shiftHue(c4, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color13")] = hex(shiftHue(c5, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color14")] = hex(shiftHue(c6, 0.0, 1.05, 0.08));
    colors[QStringLiteral("color15")] = hex(txt);

    QJsonObject out;
    out[QStringLiteral("special")] = special;
    out[QStringLiteral("colors")] = colors;
    return out;
}

void Sys::startIpcServer() {
    QString runtimeDir = ipcRuntimeBaseDir();

    QString instancesDir = runtimeDir + QStringLiteral("/criperto-notes/instances");
    QDir().mkpath(instancesDir);

    qint64 pid = QCoreApplication::applicationPid();
    QString instanceKey = QString::number(pid);
    if (isInFlatpak()) {
        instanceKey += QLatin1Char('-') + QUuid::createUuid().toString(QUuid::Id128).left(8);
    }
    m_currentInstanceSockPath = instancesDir + QLatin1Char('/') + instanceKey + QStringLiteral(".sock");
    m_currentInstanceJsonPath = instancesDir + QLatin1Char('/') + instanceKey + QStringLiteral(".json");

    QFile::remove(m_currentInstanceSockPath);
    QFile::remove(m_currentInstanceJsonPath);

    m_ipcServer = new QLocalServer(this);
    connect(m_ipcServer, &QLocalServer::newConnection, this, &Sys::onNewIpcConnection);

    m_ipcServer->listen(m_currentInstanceSockPath);

    // Enlazar criperto-notes.sock por defecto si no existe o quedó roto
    QString defaultSock = runtimeDir + QStringLiteral("/criperto-notes.sock");
    QFileInfo defaultFi(defaultSock);
    if (defaultFi.isSymLink() && !QFile::exists(defaultFi.symLinkTarget())) {
        QFile::remove(defaultSock);
    }
    if (!QFile::exists(defaultSock)) {
        QFile::link(m_currentInstanceSockPath, defaultSock);
    }

    updateInstanceStatus(QString(), false);
}

void Sys::onNewIpcConnection() {
    while (m_ipcServer && m_ipcServer->hasPendingConnections()) {
        QLocalSocket *client = m_ipcServer->nextPendingConnection();
        connect(client, &QLocalSocket::disconnected, client, &QObject::deleteLater);
        auto handleClientData = [this, client]() {
            QByteArray raw = client->readAll().trimmed();
            if (!raw.isEmpty()) {
                const QList<QByteArray> lines = raw.split('\n');
                for (const QByteArray &line : lines) {
                    QByteArray trimmed = line.trimmed();
                    if (trimmed.isEmpty()) continue;
                    QJsonDocument doc = QJsonDocument::fromJson(trimmed);
                    if (doc.isObject()) {
                        QJsonObject obj = doc.object();
                        QString action = obj[QStringLiteral("action")].toString();
                        QString target = obj[QStringLiteral("target")].toString();
                        qint64 fromPid = obj[QStringLiteral("fromPid")].toInteger();

                        if (action == QStringLiteral("take_edit_lock")) {
                            emit remoteEditLockClaimed(target, fromPid);
                        } else if (action == QStringLiteral("note_saved")) {
                            emit remoteNoteSaved(target);
                        } else if (action == QStringLiteral("note_deleted")) {
                            emit remoteNoteDeleted(target);
                        } else if (action == QStringLiteral("sync")) {
                            emit quickshellConfigChanged();
                            emit ipcCommandReceived(action, target);
                        } else {
                            emit ipcCommandReceived(action, target);
                        }
                    }
                }
            }
            if (client->bytesAvailable() == 0) {
                client->disconnectFromServer();
            }
        };
        connect(client, &QLocalSocket::readyRead, this, handleClientData);
        if (client->bytesAvailable() > 0) {
            handleClientData();
        }
    }
}

void Sys::updateInstanceStatus(const QString &notePath, bool isEditing) {
    if (m_currentInstanceJsonPath.isEmpty()) return;

    qint64 pid = QCoreApplication::applicationPid();
    qint64 now = QDateTime::currentMSecsSinceEpoch();

    QJsonObject obj;
    obj[QStringLiteral("pid")] = pid;
    obj[QStringLiteral("sock_name")] = QFileInfo(m_currentInstanceSockPath).fileName();
    obj[QStringLiteral("active_note")] = notePath;
    obj[QStringLiteral("is_editing")] = isEditing;
    obj[QStringLiteral("last_focused")] = now;

    QFile f(m_currentInstanceJsonPath);
    if (f.open(QIODevice::WriteOnly | QIODevice::Truncate | QIODevice::Text)) {
        f.write(QJsonDocument(obj).toJson(QJsonDocument::Compact));
        f.flush();
        f.close();
    }
}

bool Sys::isNoteBeingEditedElsewhere(const QString &notePath) const {
    if (notePath.trimmed().isEmpty()) return false;
    QDir dir(ipcRuntimeBaseDir() + QStringLiteral("/criperto-notes/instances"));
    if (!dir.exists()) return false;

    const QString myStem = QFileInfo(m_currentInstanceSockPath).baseName();
    const QFileInfoList entries = dir.entryInfoList({QStringLiteral("*.json")}, QDir::Files);
    for (const QFileInfo &fi : entries) {
        QString stem = fi.baseName();
        if (stem == myStem || stem.isEmpty()) continue;

        QString sockPath = dir.absoluteFilePath(stem + QStringLiteral(".sock"));
        if (!isIpcInstanceAlive(stem, sockPath)) {
            QFile::remove(fi.absoluteFilePath());
            QFile::remove(sockPath);
            continue;
        }

        QFile f(fi.absoluteFilePath());
        if (f.open(QIODevice::ReadOnly | QIODevice::Text)) {
            QJsonDocument doc = QJsonDocument::fromJson(f.readAll());
            if (doc.isObject()) {
                QJsonObject obj = doc.object();
                QString active = obj[QStringLiteral("active_note")].toString();
                bool editing = obj[QStringLiteral("is_editing")].toBool();
                if (editing && !active.isEmpty() && active == notePath) {
                    return true;
                }
            }
        }
    }
    return false;
}

static void broadcastToOtherInstances(const QJsonObject &payload, const QString &excludeStem) {
    QDir dir(ipcRuntimeBaseDir() + QStringLiteral("/criperto-notes/instances"));
    if (!dir.exists()) return;

    QByteArray data = QJsonDocument(payload).toJson(QJsonDocument::Compact) + "\n";
    const QFileInfoList entries = dir.entryInfoList({QStringLiteral("*.sock")}, QDir::Files | QDir::System);
    for (const QFileInfo &fi : entries) {
        QString stem = fi.baseName();
        if (stem == excludeStem || stem.isEmpty()) continue;

        if (!isIpcInstanceAlive(stem, fi.absoluteFilePath())) {
            QFile::remove(fi.absoluteFilePath());
            QFile::remove(dir.absoluteFilePath(stem + QStringLiteral(".json")));
            continue;
        }

        QLocalSocket sock;
        sock.connectToServer(fi.absoluteFilePath());
        if (sock.waitForConnected(80)) {
            sock.write(data);
            sock.flush();
            sock.waitForBytesWritten(80);
            sock.disconnectFromServer();
        }
    }
}

void Sys::claimEditLock(const QString &notePath) {
    qint64 pid = QCoreApplication::applicationPid();
    updateInstanceStatus(notePath, true);

    QJsonObject msg;
    msg[QStringLiteral("action")] = QStringLiteral("take_edit_lock");
    msg[QStringLiteral("target")] = notePath;
    msg[QStringLiteral("fromPid")] = pid;
    broadcastToOtherInstances(msg, QFileInfo(m_currentInstanceSockPath).baseName());
}

void Sys::broadcastNoteSaved(const QString &notePath) {
    qint64 pid = QCoreApplication::applicationPid();
    updateInstanceStatus(notePath, true);

    QJsonObject msg;
    msg[QStringLiteral("action")] = QStringLiteral("note_saved");
    msg[QStringLiteral("target")] = notePath;
    msg[QStringLiteral("fromPid")] = pid;
    broadcastToOtherInstances(msg, QFileInfo(m_currentInstanceSockPath).baseName());
}

void Sys::broadcastNoteDeleted(const QString &notePath) {
    qint64 pid = QCoreApplication::applicationPid();
    updateInstanceStatus(QString(), false);

    QJsonObject msg;
    msg[QStringLiteral("action")] = QStringLiteral("note_deleted");
    msg[QStringLiteral("target")] = notePath;
    msg[QStringLiteral("fromPid")] = pid;
    broadcastToOtherInstances(msg, QFileInfo(m_currentInstanceSockPath).baseName());
}

QString Sys::clipboardText() const {
    if (auto *cb = QGuiApplication::clipboard()) {
        const QMimeData *mime = cb->mimeData();
        if (mime) {
            if (mime->hasText()) {
                QString txt = cb->text();
                if (!txt.trimmed().isEmpty()) {
                    return txt;
                }
            } else if (mime->hasImage() || (!mime->formats().isEmpty() && !mime->hasFormat(QStringLiteral("text/plain")))) {
                // El portapapeles contiene datos que no son texto plano; evitar bloqueo con wl-paste.
                return QString();
            }
        }
    }

    // Solo consultar wl-paste si está instalado y la ventana no tiene foco activo
    static const bool hasWlPaste = !QStandardPaths::findExecutable(QStringLiteral("wl-paste")).isEmpty();
    if (!hasWlPaste) return QString();

    // Fallback nativo para Wayland cuando la ventana aún no tiene foco activo
    QProcess proc;
    proc.start(QStringLiteral("wl-paste"), {QStringLiteral("-n"), QStringLiteral("--type"), QStringLiteral("text/plain")});
    if (proc.waitForFinished(100)) {
        if (proc.exitCode() == 0) {
            QString out = QString::fromUtf8(proc.readAllStandardOutput());
            if (!out.trimmed().isEmpty()) {
                return out;
            }
        }
    } else {
        proc.kill();
        proc.waitForFinished(30);
    }

    return QString();
}

void Sys::setClipboardText(const QString &text) {
    if (auto *cb = QGuiApplication::clipboard()) {
        cb->setText(text);
    }
}

bool Sys::hasTouchscreen() const {
    if (m_hasTouchscreen != -1) {
        return m_hasTouchscreen == 1;
    }

    m_hasTouchscreen = 0;
    QFile devFile(QStringLiteral("/proc/bus/input/devices"));
    if (devFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&devFile);
        QString content = in.readAll();
        if (content.contains(QStringLiteral("touchscreen"), Qt::CaseInsensitive)) {
            m_hasTouchscreen = 1;
        }
    }
    return m_hasTouchscreen == 1;
}

QString Sys::homeDir() const {
    return QDir::homePath();
}

QString Sys::documentsDir() const {
    QString doc = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    if (doc.isEmpty()) {
        doc = QDir::homePath() + QStringLiteral("/Documentos");
    }
    return doc;
}

QString Sys::dataShareDir() const {
    QString devDir = QDir::currentPath();
    if (QFile::exists(devDir + QStringLiteral("/qml/Main.qml"))) {
        return devDir;
    }
    QString xdgData = xdgDataBaseDir() + QStringLiteral("/criperto-notes");
    if (QFile::exists(xdgData)) {
        return xdgData;
    }
    QString userShareNotes = QDir::homePath() + QStringLiteral("/.local/share/criperto-notes");
    if (QFile::exists(userShareNotes)) {
        return userShareNotes;
    }
    QString exeShare = QCoreApplication::applicationDirPath() + QStringLiteral("/../share/criperto-notes");
    if (QFile::exists(exeShare)) {
        return QDir::cleanPath(exeShare);
    }
    if (QFile::exists(QStringLiteral("/app/share/criperto-notes"))) {
        return QStringLiteral("/app/share/criperto-notes");
    }
    if (QFile::exists(QStringLiteral("/usr/share/criperto-notes"))) {
        return QStringLiteral("/usr/share/criperto-notes");
    }
    return isInFlatpak() ? QStringLiteral("/app/share/criperto-notes") : QStringLiteral("/usr/share/criperto-notes");
}

QString Sys::appExecutable() const {
    return QCoreApplication::applicationFilePath();
}

static bool isForcedNoSyncConfigured() {
    if (qEnvironmentVariableIsSet("NOTAS_NO_SYNC") || qEnvironmentVariableIsSet("NOTAS_STANDALONE")) {
        return true;
    }
    const QString home = QDir::homePath();
    QString cfgDir = qEnvironmentVariable("XDG_CONFIG_HOME");
    if (cfgDir.isEmpty()) cfgDir = home + QStringLiteral("/.config");

    // 1. config.json en criperto-notes
    const QString jsonPath = cfgDir + QStringLiteral("/criperto-notes/config.json");
    if (QFile::exists(jsonPath)) {
        QFile cfgFile(jsonPath);
        if (cfgFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
            QJsonDocument doc = QJsonDocument::fromJson(cfgFile.readAll());
            if (doc.isObject()) {
                QJsonObject obj = doc.object();
                if (obj.contains(QStringLiteral("noSync")) && obj[QStringLiteral("noSync")].toBool(false)) {
                    return true;
                }
                if (obj.contains(QStringLiteral("no_sync")) && obj[QStringLiteral("no_sync")].toBool(false)) {
                    return true;
                }
                if (obj.contains(QStringLiteral("sync")) && !obj[QStringLiteral("sync")].toBool(true)) {
                    return true;
                }
                if (obj.contains(QStringLiteral("syncWithQuickshell")) && !obj[QStringLiteral("syncWithQuickshell")].toBool(true)) {
                    return true;
                }
            }
            cfgFile.close();
        }
    }
    // 2. Archivos adicionales de configuración (.conf, .toml)
    const QStringList extraFiles = {
        cfgDir + QStringLiteral("/criperto-notes/config.conf"),
        cfgDir + QStringLiteral("/criperto-notes/config.toml"),
        resolveQuickshellConfigFile(QStringLiteral("notes.conf"))
    };
    for (const QString &extraPath : extraFiles) {
        if (QFile::exists(extraPath)) {
            QFile ef(extraPath);
            if (ef.open(QIODevice::ReadOnly | QIODevice::Text)) {
                QTextStream in(&ef);
                while (!in.atEnd()) {
                    QString line = in.readLine().trimmed();
                    if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
                    int eq = line.indexOf('=');
                    if (eq != -1) {
                        QString k = line.left(eq).trimmed().toLower();
                        QString v = line.mid(eq + 1).trimmed().toLower();
                        if ((k == QStringLiteral("nosync") || k == QStringLiteral("no_sync")) && (v == QStringLiteral("true") || v == QStringLiteral("1"))) {
                            return true;
                        }
                        if ((k == QStringLiteral("sync") || k == QStringLiteral("syncwithquickshell")) && (v == QStringLiteral("false") || v == QStringLiteral("0"))) {
                            return true;
                        }
                    }
                }
                ef.close();
            }
        }
    }
    return false;
}

bool Sys::moveToTrash(const QString &filePath) {
    if (filePath.isEmpty()) return false;
    QFileInfo fi(filePath);
    if (!fi.exists()) return false;
    return QFile::moveToTrash(filePath);
}

bool Sys::fileExists(const QString &filePath) const {
    if (filePath.isEmpty()) return false;
    return QFile::exists(filePath);
}

bool Sys::renameFile(const QString &oldPath, const QString &newPath) {
    if (oldPath.isEmpty() || newPath.isEmpty() || !QFile::exists(oldPath)) return false;
    if (QFile::exists(newPath)) return false;
    QFileInfo fi(newPath);
    fi.dir().mkpath(QStringLiteral("."));
    return QFile::rename(oldPath, newPath);
}

bool Sys::ensureDir(const QString &path) const {
    if (path.isEmpty()) return false;
    return QDir().mkpath(path);
}

static QString xdgTrashBaseDir() {
    const QString xdgData = QString::fromUtf8(qgetenv("XDG_DATA_HOME")).trimmed();
    if (!xdgData.isEmpty()) {
        return QDir::cleanPath(xdgData + QStringLiteral("/Trash"));
    }
    const QString genericData = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
    if (!genericData.isEmpty()) {
        return QDir::cleanPath(genericData + QStringLiteral("/Trash"));
    }
    return QDir::cleanPath(QDir::homePath() + QStringLiteral("/.local/share/Trash"));
}

static bool parseTrashInfoFile(const QString &infoPath, QString &outOriginalPath, QString &outDeletionDate) {
    QFile f(infoPath);
    if (!f.open(QIODevice::ReadOnly | QIODevice::Text)) return false;
    QTextStream in(&f);
    bool inSection = false;
    while (!in.atEnd()) {
        const QString rawLine = in.readLine();
        const QString trimmed = rawLine.trimmed();
        if (trimmed.isEmpty() || trimmed.startsWith(QLatin1Char('#'))) continue;
        if (trimmed.startsWith(QLatin1Char('[')) && trimmed.endsWith(QLatin1Char(']'))) {
            inSection = (trimmed == QStringLiteral("[Trash Info]"));
            continue;
        }
        if (!inSection) continue;
        if (rawLine.startsWith(QStringLiteral("Path="))) {
            const QByteArray encoded = rawLine.mid(5).trimmed().toUtf8();
            outOriginalPath = QDir::cleanPath(QString::fromUtf8(QByteArray::fromPercentEncoding(encoded)));
        } else if (rawLine.startsWith(QStringLiteral("DeletionDate="))) {
            outDeletionDate = rawLine.mid(13).trimmed();
        }
    }
    return !outOriginalPath.isEmpty();
}

static bool copyDirRecursively(const QString &srcDir, const QString &dstDir) {
    QDir src(srcDir);
    if (!src.exists()) return false;
    if (!QDir().mkpath(dstDir)) return false;
    const QFileInfoList entries = src.entryInfoList(QDir::NoDotAndDotDot | QDir::AllEntries | QDir::Hidden);
    for (const QFileInfo &entry : entries) {
        const QString dstPath = dstDir + QLatin1Char('/') + entry.fileName();
        if (entry.isDir()) {
            if (!copyDirRecursively(entry.absoluteFilePath(), dstPath)) return false;
        } else {
            if (!QFile::copy(entry.absoluteFilePath(), dstPath)) return false;
        }
    }
    return true;
}

static qint64 entrySizeBytes(const QFileInfo &fi) {
    if (!fi.exists()) return 0;
    if (!fi.isDir()) return fi.size();
    qint64 total = 0;
    QDirIterator it(fi.absoluteFilePath(), QDir::Files | QDir::Hidden, QDirIterator::Subdirectories);
    while (it.hasNext()) {
        it.next();
        total += it.fileInfo().size();
    }
    return total;
}

static QString uniqueRestoreTarget(const QString &desiredPath, bool isDir) {
    if (!QFileInfo::exists(desiredPath)) return desiredPath;
    const QFileInfo fi(desiredPath);
    const QString parentDir = fi.absolutePath();
    QString baseName = isDir ? fi.fileName() : fi.completeBaseName();
    const QString ext = (!isDir && !fi.suffix().isEmpty()) ? (QLatin1Char('.') + fi.suffix()) : QString();
    int counter = 2;
    while (true) {
        const QString candidate = parentDir + QLatin1Char('/') + baseName + QStringLiteral(" (%1)").arg(counter) + ext;
        if (!QFileInfo::exists(candidate)) return candidate;
        counter++;
    }
}

QVariantList Sys::listTrashEntries(const QString &notesDir) const {
    QVariantList result;
    const QString cleanNotesDir = QDir::cleanPath(notesDir);
    if (cleanNotesDir.isEmpty()) return result;
    const QString notesPrefix = cleanNotesDir.endsWith(QLatin1Char('/')) ? cleanNotesDir : (cleanNotesDir + QLatin1Char('/'));

    const QString trashBase = xdgTrashBaseDir();
    const QString infoDirPath = trashBase + QStringLiteral("/info");
    const QString filesDirPath = trashBase + QStringLiteral("/files");

    QDir infoDir(infoDirPath);
    if (!infoDir.exists()) return result;

    const QFileInfoList infoFiles = infoDir.entryInfoList(QStringList() << QStringLiteral("*.trashinfo"), QDir::Files | QDir::Readable);
    for (const QFileInfo &infoFi : infoFiles) {
        const QString fileName = infoFi.fileName();
        if (!fileName.endsWith(QStringLiteral(".trashinfo"))) continue;
        const QString entryId = fileName.left(fileName.length() - 10);
        if (entryId.isEmpty() || entryId.contains(QLatin1Char('/'))) continue;

        QString origPath;
        QString deletionDate;
        if (!parseTrashInfoFile(infoFi.absoluteFilePath(), origPath, deletionDate)) continue;
        if (!origPath.startsWith(notesPrefix)) continue;

        const QString trashedPath = filesDirPath + QLatin1Char('/') + entryId;
        const QFileInfo trashedFi(trashedPath);
        if (!trashedFi.exists()) continue;

        const QString relPath = origPath.mid(notesPrefix.length());
        QVariantMap item;
        item.insert(QStringLiteral("id"), entryId);
        item.insert(QStringLiteral("name"), QFileInfo(origPath).fileName());
        item.insert(QStringLiteral("originalPath"), origPath);
        item.insert(QStringLiteral("relativePath"), relPath);
        item.insert(QStringLiteral("deletionDate"), deletionDate);
        item.insert(QStringLiteral("isDir"), trashedFi.isDir());
        item.insert(QStringLiteral("sizeBytes"), entrySizeBytes(trashedFi));
        result.append(item);
    }

    std::sort(result.begin(), result.end(), [](const QVariant &a, const QVariant &b) {
        return a.toMap().value(QStringLiteral("deletionDate")).toString()
             > b.toMap().value(QStringLiteral("deletionDate")).toString();
    });
    return result;
}

QVariantMap Sys::restoreTrashEntry(const QString &entryId, const QString &notesDir) const {
    QVariantMap out;
    out.insert(QStringLiteral("ok"), false);

    if (entryId.isEmpty() || entryId.contains(QLatin1Char('/')) || entryId == QStringLiteral("..") || entryId == QStringLiteral(".")) {
        out.insert(QStringLiteral("error"), QStringLiteral("invalid_entry_id"));
        return out;
    }

    const QString cleanNotesDir = QDir::cleanPath(notesDir);
    if (cleanNotesDir.isEmpty()) {
        out.insert(QStringLiteral("error"), QStringLiteral("invalid_notes_dir"));
        return out;
    }
    const QString notesPrefix = cleanNotesDir.endsWith(QLatin1Char('/')) ? cleanNotesDir : (cleanNotesDir + QLatin1Char('/'));

    const QString trashBase = xdgTrashBaseDir();
    const QString infoPath = trashBase + QStringLiteral("/info/") + entryId + QStringLiteral(".trashinfo");
    const QString filesPath = trashBase + QStringLiteral("/files/") + entryId;

    QString origPath;
    QString deletionDate;
    if (!parseTrashInfoFile(infoPath, origPath, deletionDate)) {
        out.insert(QStringLiteral("error"), QStringLiteral("missing_trashinfo"));
        return out;
    }
    if (!origPath.startsWith(notesPrefix)) {
        out.insert(QStringLiteral("error"), QStringLiteral("outside_notes_dir"));
        return out;
    }

    const QFileInfo trashedFi(filesPath);
    if (!trashedFi.exists()) {
        out.insert(QStringLiteral("error"), QStringLiteral("missing_trashed_file"));
        return out;
    }

    const QString targetPath = uniqueRestoreTarget(origPath, trashedFi.isDir());
    QDir().mkpath(QFileInfo(targetPath).absolutePath());

    bool moved = QFile::rename(filesPath, targetPath);
    if (!moved) {
        if (trashedFi.isDir()) {
            if (copyDirRecursively(filesPath, targetPath)) {
                QDir(filesPath).removeRecursively();
                moved = true;
            }
        } else {
            if (QFile::copy(filesPath, targetPath)) {
                QFile::remove(filesPath);
                moved = true;
            }
        }
    }

    if (!moved) {
        out.insert(QStringLiteral("error"), QStringLiteral("move_failed"));
        return out;
    }

    QFile::remove(infoPath);
    out.insert(QStringLiteral("ok"), true);
    out.insert(QStringLiteral("restoredPath"), targetPath);
    out.insert(QStringLiteral("relativePath"), targetPath.mid(notesPrefix.length()));
    return out;
}

bool Sys::purgeTrashEntry(const QString &entryId) const {
    if (entryId.isEmpty() || entryId.contains(QLatin1Char('/')) || entryId == QStringLiteral("..") || entryId == QStringLiteral(".")) {
        return false;
    }
    const QString trashBase = xdgTrashBaseDir();
    const QString infoPath = trashBase + QStringLiteral("/info/") + entryId + QStringLiteral(".trashinfo");
    const QString filesPath = trashBase + QStringLiteral("/files/") + entryId;

    bool dataRemoved = true;
    const QFileInfo fi(filesPath);
    if (fi.exists()) {
        dataRemoved = fi.isDir() ? QDir(filesPath).removeRecursively() : QFile::remove(filesPath);
    }
    bool infoRemoved = !QFile::exists(infoPath) || QFile::remove(infoPath);
    return dataRemoved && infoRemoved;
}

bool Sys::movePath(const QString &oldPath, const QString &newPath) {
    if (oldPath.isEmpty() || newPath.isEmpty()) return false;
    const QString cleanOld = QDir::cleanPath(oldPath);
    const QString cleanNew = QDir::cleanPath(newPath);
    if (cleanOld == cleanNew || !QFileInfo::exists(cleanOld) || QFileInfo::exists(cleanNew)) {
        return false;
    }
    QDir().mkpath(QFileInfo(cleanNew).absolutePath());
    if (QFile::rename(cleanOld, cleanNew)) {
        return true;
    }
    const QFileInfo fi(cleanOld);
    if (fi.isDir()) {
        if (copyDirRecursively(cleanOld, cleanNew)) {
            QDir(cleanOld).removeRecursively();
            return true;
        }
        return false;
    }
    if (QFile::copy(cleanOld, cleanNew)) {
        QFile::remove(cleanOld);
        return true;
    }
    return false;
}

QVariantList Sys::listAssetFiles(const QString &notesDir) const {
    QVariantList out;
    const QString cleanNotesDir = QDir::cleanPath(notesDir);
    if (cleanNotesDir.isEmpty() || !QDir(cleanNotesDir).exists()) return out;
    const QString notesPrefix = cleanNotesDir.endsWith(QLatin1Char('/')) ? cleanNotesDir : (cleanNotesDir + QLatin1Char('/'));

    QDirIterator it(cleanNotesDir, QDir::Files | QDir::Readable, QDirIterator::Subdirectories);
    while (it.hasNext()) {
        const QString absPath = QDir::cleanPath(it.next());
        if (!absPath.startsWith(notesPrefix)) continue;
        const QString relPath = absPath.mid(notesPrefix.length());
        // Solo escanear archivos dentro de carpetas assets/ (raíz o subcarpetas/notas-carpeta)
        if (!relPath.startsWith(QStringLiteral("assets/")) && !relPath.contains(QStringLiteral("/assets/"))) {
            continue;
        }
        const QFileInfo fi = it.fileInfo();
        QVariantMap item;
        item.insert(QStringLiteral("path"), absPath);
        item.insert(QStringLiteral("relativePath"), relPath);
        item.insert(QStringLiteral("sizeBytes"), fi.size());
        out.append(item);
    }

    std::sort(out.begin(), out.end(), [](const QVariant &a, const QVariant &b) {
        return a.toMap().value(QStringLiteral("relativePath")).toString()
             < b.toMap().value(QStringLiteral("relativePath")).toString();
    });
    return out;
}

bool Sys::hasQuickshellConfig() const {
    if (isForcedNoSyncConfigured()) {
        return false;
    }
    return hasAnyQuickshellConfigFiles();
}

bool Sys::wmNeedsWindowControls() const {
    const QString cli = QString::fromUtf8(qgetenv("NOTAS_WINDOW_CONTROLS")).trimmed().toLower();
    if (cli == QStringLiteral("always")) return true;
    if (cli == QStringLiteral("never")) return false;

    if (qEnvironmentVariableIsSet("HYPRLAND_INSTANCE_SIGNATURE") ||
        qEnvironmentVariableIsSet("SWAYSOCK") ||
        qEnvironmentVariableIsSet("NIRI_SOCKET")) {
        return false;
    }
    const QString desktop = QString::fromUtf8(qgetenv("XDG_CURRENT_DESKTOP")).toLower();
    const QString session = QString::fromUtf8(qgetenv("DESKTOP_SESSION")).toLower();
    if (desktop.contains(QStringLiteral("wayfire")) ||
        desktop.contains(QStringLiteral("quantum")) ||
        session.contains(QStringLiteral("wayfire")) ||
        session.contains(QStringLiteral("quantum")) ||
        qEnvironmentVariableIsSet("WAYFIRE_CONFIG_FILE")) {
        return true;
    }
    return true;
}

bool Sys::windowControlsOnLeft() const {
    if (m_windowControlsOnLeftCached) {
        return m_windowControlsOnLeft;
    }

    const QString cli = QString::fromUtf8(qgetenv("NOTAS_WINDOW_CONTROLS_SIDE")).trimmed().toLower();
    if (cli == QStringLiteral("left")) {
        m_windowControlsOnLeft = true;
        m_windowControlsOnLeftCached = true;
        return true;
    }
    if (cli == QStringLiteral("right")) {
        m_windowControlsOnLeft = false;
        m_windowControlsOnLeftCached = true;
        return false;
    }

    const QString home = QDir::homePath();

    // 1. GSettings / dconf (GNOME, Pantheon, elementary, MATE, Cinnamon, Budgie)
    static const bool hasGsettings = !QStandardPaths::findExecutable(QStringLiteral("gsettings")).isEmpty();
    if (hasGsettings) {
        QProcess gsettings;
        gsettings.start(QStringLiteral("gsettings"), {QStringLiteral("get"), QStringLiteral("org.gnome.desktop.wm.preferences"), QStringLiteral("button-layout")});
        if (gsettings.waitForFinished(100)) {
            QString layout = QString::fromUtf8(gsettings.readAllStandardOutput()).trimmed();
            layout.remove(QLatin1Char('\''));
            layout.remove(QLatin1Char('"'));
            if (!layout.isEmpty() && layout.contains(QLatin1Char(':'))) {
                const QString leftPart = layout.section(QLatin1Char(':'), 0, 0).toLower();
                if (leftPart.contains(QStringLiteral("close")) ||
                    leftPart.contains(QStringLiteral("minimize")) ||
                    leftPart.contains(QStringLiteral("maximize"))) {
                    m_windowControlsOnLeft = true;
                    m_windowControlsOnLeftCached = true;
                    return true;
                }
                m_windowControlsOnLeft = false;
                m_windowControlsOnLeftCached = true;
                return false;
            }
        } else {
            gsettings.kill();
            gsettings.waitForFinished(30);
        }
    }

    // 2. KDE Plasma (~/.config/kwinrc [org.kde.kdecoration2] ButtonsOnLeft)
    QFile kwinFile(home + QStringLiteral("/.config/kwinrc"));
    if (kwinFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&kwinFile);
        bool inSection = false;
        while (!in.atEnd()) {
            const QString line = in.readLine().trimmed();
            if (line.startsWith(QLatin1Char('['))) {
                inSection = (line == QStringLiteral("[org.kde.kdecoration2]"));
            } else if (inSection && line.startsWith(QStringLiteral("ButtonsOnLeft="))) {
                const QString val = line.section(QLatin1Char('='), 1).trimmed();
                if (val.contains(QLatin1Char('X')) || val.contains(QLatin1Char('M')) || val.contains(QLatin1Char('I'))) {
                    m_windowControlsOnLeft = true;
                    m_windowControlsOnLeftCached = true;
                    return true;
                }
            }
        }
    }

    // 3. XFCE (~/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml)
    QFile xfceFile(home + QStringLiteral("/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml"));
    if (xfceFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&xfceFile);
        while (!in.atEnd()) {
            const QString line = in.readLine();
            if (line.contains(QStringLiteral("button_layout"))) {
                const int valIdx = line.indexOf(QStringLiteral("value=\""));
                if (valIdx != -1) {
                    const int endIdx = line.indexOf(QLatin1Char('"'), valIdx + 7);
                    if (endIdx != -1) {
                        const QString bl = line.mid(valIdx + 7, endIdx - (valIdx + 7));
                        const QString leftPart = bl.section(QLatin1Char('|'), 0, 0);
                        if (leftPart.contains(QLatin1Char('C')) || leftPart.contains(QLatin1Char('H')) || leftPart.contains(QLatin1Char('M'))) {
                            m_windowControlsOnLeft = true;
                            m_windowControlsOnLeftCached = true;
                            return true;
                        }
                    }
                }
            }
        }
    }

    // 4. Wayfire (~/.config/wayfire.ini)
    QFile wayfireFile(home + QStringLiteral("/.config/wayfire.ini"));
    if (wayfireFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&wayfireFile);
        while (!in.atEnd()) {
            const QString line = in.readLine().trimmed().toLower();
            if (line.startsWith(QStringLiteral("button_order")) || line.startsWith(QStringLiteral("titlebar_layout"))) {
                if (line.contains(QStringLiteral("left")) || (line.contains(QStringLiteral("close")) && line.indexOf(QStringLiteral("close")) < line.indexOf(QStringLiteral("minimize")))) {
                    // Si declara explícitamente close a la izquierda
                    if (line.contains(QLatin1Char(':')) && line.section(QLatin1Char(':'), 0, 0).contains(QStringLiteral("close"))) {
                        m_windowControlsOnLeft = true;
                        m_windowControlsOnLeftCached = true;
                        return true;
                    }
                }
            }
        }
    }

    m_windowControlsOnLeft = false;
    m_windowControlsOnLeftCached = true;
    return false;
}

void Sys::startSystemMove(QObject *windowObj) {
    if (!windowObj) return;
    auto *win = qobject_cast<QWindow*>(windowObj);
    if (!win) {
        auto *item = qobject_cast<QQuickItem*>(windowObj);
        if (item) win = item->window();
    }
    if (win) {
        win->startSystemMove();
    }
}

namespace {
struct FontResolution {
    QString family;
    QString provenance;
};

QString readKeyValueFromConf(const QString &filePath, const QString &exactKey) {
    QFile f(filePath);
    if (!f.open(QIODevice::ReadOnly | QIODevice::Text)) return QString();
    QTextStream in(&f);
    while (!in.atEnd()) {
        const QString line = in.readLine().trimmed();
        if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
        const int eq = line.indexOf('=');
        if (eq == -1) continue;
        if (line.left(eq).trimmed() == exactKey) {
            QString val = line.mid(eq + 1).trimmed();
            if (!val.isEmpty()) return val;
        }
    }
    return QString();
}

QString readQtctFontKey(const QString &keyName) {
    const QStringList paths = {
        resolveConfigFile(QStringLiteral("qt6ct/qt6ct.conf")),
        resolveConfigFile(QStringLiteral("qt5ct/qt5ct.conf"))
    };
    for (const QString &p : paths) {
        QString val = readKeyValueFromConf(p, keyName);
        if (!val.isEmpty()) {
            if (val.startsWith('"') && val.endsWith('"') && val.length() >= 2) {
                val = val.mid(1, val.length() - 2);
            }
            const QStringList parts = val.split(',');
            if (!parts.isEmpty() && !parts[0].trimmed().isEmpty()) {
                return parts[0].trimmed();
            }
        }
    }
    return QString();
}

FontResolution resolveBodyFont() {
    // 1. Quickshell / CripertoShell font config
    const QString qsFontPath = resolveQuickshellConfigFile(QStringLiteral("font.conf"));
    QString val = readKeyValueFromConf(qsFontPath, QStringLiteral("fontFamily"));
    if (val.isEmpty()) val = readKeyValueFromConf(qsFontPath, QStringLiteral("systemFontFamily"));
    if (!val.isEmpty()) return { val, QStringLiteral("[CripertoShell font.conf]") };

    // 2. qt6ct / qt5ct font config
    val = readQtctFontKey(QStringLiteral("general"));
    if (!val.isEmpty()) return { val, QStringLiteral("[Tema Qt / qt6ct]") };

    // 3. Qt application font
    QString appFont = QGuiApplication::font().family();
    if (!appFont.isEmpty() && appFont != QStringLiteral("Sans Serif") && appFont != QStringLiteral("Sans")) {
        return { appFont, QStringLiteral("[Tema Qt / QGuiApplication]") };
    }

    // 4. Fallback de código abierto (SIL Open Font License 1.1)
    const QStringList openSourceCandidates = {
        QStringLiteral("Plus Jakarta Sans"),
        QStringLiteral("Outfit"),
        QStringLiteral("Inter"),
        QStringLiteral("Noto Sans"),
        QStringLiteral("Roboto"),
        QStringLiteral("DejaVu Sans")
    };
    const QStringList installed = QFontDatabase::families();
    for (const QString &cand : openSourceCandidates) {
        if (installed.contains(cand, Qt::CaseInsensitive)) {
            return { cand, QStringLiteral("[Fallback SIL OFL]") };
        }
    }
    return { QStringLiteral("Plus Jakarta Sans"), QStringLiteral("[Fallback SIL OFL]") };
}

FontResolution resolveDisplayFont() {
    const QString qsFontPath = resolveQuickshellConfigFile(QStringLiteral("font.conf"));
    const QString val = readKeyValueFromConf(qsFontPath, QStringLiteral("fontFamilyDisplay"));
    if (!val.isEmpty()) return { val, QStringLiteral("[CripertoShell font.conf]") };
    return resolveBodyFont();
}

FontResolution resolveRoundedFont() {
    const QString qsFontPath = resolveQuickshellConfigFile(QStringLiteral("font.conf"));
    const QString val = readKeyValueFromConf(qsFontPath, QStringLiteral("fontFamilyRounded"));
    if (!val.isEmpty()) return { val, QStringLiteral("[CripertoShell font.conf]") };
    return resolveBodyFont();
}

FontResolution resolveMonospaceFont() {
    // 1. Quickshell / CripertoShell font config
    const QString qsFontPath = resolveQuickshellConfigFile(QStringLiteral("font.conf"));
    QString val = readKeyValueFromConf(qsFontPath, QStringLiteral("systemMonospaceFontFamily"));
    if (!val.isEmpty()) return { val, QStringLiteral("[CripertoShell font.conf]") };

    // 2. qt6ct / qt5ct fixed font
    val = readQtctFontKey(QStringLiteral("fixed"));
    if (!val.isEmpty()) return { val, QStringLiteral("[Tema Qt / qt6ct]") };

    // 3. Qt Fixed Font
    QString fixed = QFontDatabase::systemFont(QFontDatabase::FixedFont).family();
    if (!fixed.isEmpty() && fixed != QStringLiteral("Monospace") && fixed != QStringLiteral("Courier")) {
        return { fixed, QStringLiteral("[Tema Qt / QGuiApplication]") };
    }
    // 4. Open source monospace
    const QStringList monoCandidates = {
        QStringLiteral("JetBrains Mono"),
        QStringLiteral("JetBrainsMono Nerd Font"),
        QStringLiteral("Fira Code"),
        QStringLiteral("Cascadia Code"),
        QStringLiteral("Source Code Pro"),
        QStringLiteral("DejaVu Sans Mono")
    };
    const QStringList installed = QFontDatabase::families();
    for (const QString &cand : monoCandidates) {
        if (installed.contains(cand, Qt::CaseInsensitive)) {
            return { cand, QStringLiteral("[Fallback SIL OFL]") };
        }
    }
    return { QStringLiteral("JetBrains Mono"), QStringLiteral("[Fallback SIL OFL]") };
}
} // namespace

void Sys::invalidateFontCache() {
    m_cachedBodyFont.clear();
    m_cachedDisplayFont.clear();
    m_cachedRoundedFont.clear();
    m_cachedMonoFont.clear();
}

QString Sys::systemFontFamily() const {
    if (m_cachedBodyFont.isEmpty()) m_cachedBodyFont = resolveBodyFont().family;
    return m_cachedBodyFont;
}

QString Sys::systemFontFamilyDisplay() const {
    if (m_cachedDisplayFont.isEmpty()) m_cachedDisplayFont = resolveDisplayFont().family;
    return m_cachedDisplayFont;
}

QString Sys::systemFontFamilyRounded() const {
    if (m_cachedRoundedFont.isEmpty()) m_cachedRoundedFont = resolveRoundedFont().family;
    return m_cachedRoundedFont;
}

QString Sys::systemMonospaceFontFamily() const {
    if (m_cachedMonoFont.isEmpty()) m_cachedMonoFont = resolveMonospaceFont().family;
    return m_cachedMonoFont;
}

void Sys::printStartupDiagnostics() const {
    if (qEnvironmentVariableIsSet("NOTAS_QUIET")) return;
    const QString configPath = xdgConfigBaseDir() + QStringLiteral("/criperto-notes/config.json");
    const bool forcedNoSync = isForcedNoSyncConfigured();
    const bool qsDetected = hasQuickshellConfig();
    const QString qsStatus = qsDetected
        ? (QStringLiteral("Detectado e integrado (") + quickshellConfigRootLabel() + QStringLiteral(")"))
        : (forcedNoSync ? QStringLiteral("Desactivado por config (noSync / standalone)") : QStringLiteral("No detectado (Modo Standalone)"));

    const FontResolution bodyInfo = resolveBodyFont();
    const FontResolution dispInfo = resolveDisplayFont();
    const FontResolution monoInfo = resolveMonospaceFont();

    auto formatRow = [](const QString &label, const QString &value) -> QString {
        QString val = value;
        if (val.length() > 57) {
            val = val.left(54) + QStringLiteral("...");
        }
        QString paddedVal = val.leftJustified(57, ' ', true);
        return QStringLiteral("│ • ") + label.leftJustified(14, ' ', true) + QStringLiteral(": ") + paddedVal + QStringLiteral(" │\n");
    };

    fprintf(stdout, "\n");
    fprintf(stdout, "╭─────────────────────────────────────────────────────────────────────────────╮\n");
    QString appVer = qEnvironmentVariable("NOTAS_APP_VERSION", "0.4.8");
    QString titleLine = QStringLiteral("│ 📝 io.github.criperto.notes v") + appVer + QStringLiteral(" (criperto-notes)");
    titleLine = titleLine.leftJustified(77, ' ') + QStringLiteral("│\n");
    fprintf(stdout, "%s", titleLine.toUtf8().constData());
    fprintf(stdout, "│    Editor nativo de notas en Markdown para Wayland                          │\n");
    fprintf(stdout, "├─────────────────────────────────────────────────────────────────────────────┤\n");
    fprintf(stdout, "%s", formatRow(QStringLiteral("Configuración"), configPath).toUtf8().constData());
    fprintf(stdout, "%s", formatRow(QStringLiteral("Quickshell"), qsStatus).toUtf8().constData());
    fprintf(stdout, "%s", formatRow(QStringLiteral("Fuente Texto"), bodyInfo.family + QStringLiteral(" ") + bodyInfo.provenance).toUtf8().constData());
    fprintf(stdout, "%s", formatRow(QStringLiteral("Fuente Display"), dispInfo.family + QStringLiteral(" ") + dispInfo.provenance).toUtf8().constData());
    fprintf(stdout, "%s", formatRow(QStringLiteral("Fuente Mono"), monoInfo.family + QStringLiteral(" ") + monoInfo.provenance).toUtf8().constData());
    fprintf(stdout, "%s", formatRow(QStringLiteral("Motor Spell"), QStringLiteral("Spellbook (integrado)")).toUtf8().constData());
    fprintf(stdout, "╰─────────────────────────────────────────────────────────────────────────────╯\n\n");
    fflush(stdout);
}

QString Sys::env(const QString &name, const QString &fallback) const {
    QByteArray val = qgetenv(name.toUtf8().constData());
    if (val.isEmpty()) return fallback;
    return QString::fromUtf8(val);
}

bool Sys::hasCommand(const QString &cmd) const {
    if (cmd.trimmed().isEmpty()) return false;
    return !QStandardPaths::findExecutable(cmd.trimmed()).isEmpty();
}

bool Sys::execDetached(const QStringList &args) const {
    if (args.isEmpty()) return false;
    QProcess proc;
    proc.setProgram(args.first());
    proc.setArguments(args.mid(1));
    proc.setStandardInputFile(QProcess::nullDevice());
    proc.setStandardOutputFile(QProcess::nullDevice());
    proc.setStandardErrorFile(QProcess::nullDevice());
    return proc.startDetached();
}

bool Sys::clipboardHasImage() const {
    auto *cb = QGuiApplication::clipboard();
    if (!cb) return false;
    const QMimeData *mime = cb->mimeData();
    if (!mime) return false;
    if (mime->hasImage()) return true;

    if (mime->hasUrls()) {
        const auto urls = mime->urls();
        if (!urls.isEmpty()) {
            QString path = urls.first().toLocalFile();
            QString ext = QFileInfo(path).suffix().toLower();
            return (ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "webp" || ext == "gif" || ext == "svg" || ext == "bmp");
        }
    }
    return false;
}

QString Sys::pasteClipboardImage(const QString &destDir, const QString &baseName, const QString &relPrefix) {
    auto *cb = QGuiApplication::clipboard();
    if (!cb) return QString();
    const QMimeData *mime = cb->mimeData();
    if (!mime) return QString();

    QDir dir(destDir);
    if (!dir.exists()) {
        dir.mkpath(QStringLiteral("."));
    }

    if (mime->hasImage()) {
        QImage img = qvariant_cast<QImage>(mime->imageData());
        if (!img.isNull()) {
            QString destName = baseName + QStringLiteral(".png");
            QString fullPath = dir.filePath(destName);
            if (img.save(fullPath, "PNG")) {
                return relPrefix + destName;
            }
        }
    }

    if (mime->hasUrls()) {
        const auto urls = mime->urls();
        if (!urls.isEmpty()) {
            QString srcPath = urls.first().toLocalFile();
            QFileInfo srcFi(srcPath);
            QString ext = srcFi.suffix().toLower();
            if (ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "webp" || ext == "gif" || ext == "svg" || ext == "bmp") {
                QString destName = baseName + QStringLiteral(".") + ext;
                QString fullPath = dir.filePath(destName);
                if (QFile::copy(srcPath, fullPath)) {
                    return relPrefix + destName;
                }
            }
        }
    }

    return QString();
}

static bool setClipboardQImage(const QImage &img) {
    if (img.isNull()) return false;
    auto *cb = QGuiApplication::clipboard();
    if (!cb) return false;
    cb->setImage(img, QClipboard::Clipboard);

    // En Wayland, si wl-copy está disponible, propagar PNG de forma asíncrona para que persista al cerrar la ventana.
    if (qEnvironmentVariableIsSet("WAYLAND_DISPLAY") && !QStandardPaths::findExecutable(QStringLiteral("wl-copy")).isEmpty()) {
        QByteArray pngBytes;
        QBuffer buf(&pngBytes);
        if (buf.open(QIODevice::WriteOnly) && img.save(&buf, "PNG")) {
            auto *proc = new QProcess(QGuiApplication::instance());
            proc->setProgram(QStringLiteral("wl-copy"));
            proc->setArguments({ QStringLiteral("--type"), QStringLiteral("image/png") });
            QObject::connect(proc, &QProcess::finished, proc, &QObject::deleteLater);
            QObject::connect(proc, &QProcess::errorOccurred, proc, [proc](QProcess::ProcessError) {
                proc->deleteLater();
            });
            QObject::connect(proc, &QProcess::started, proc, [proc, pngBytes]() {
                proc->write(pngBytes);
                proc->closeWriteChannel();
            });
            proc->start();
        }
    }
    return true;
}

bool Sys::copyImageToClipboard(const QString &sourcePathOrUrl) {
    QString raw = sourcePathOrUrl.trimmed();
    if (raw.isEmpty()) return false;

    QString localPath = raw;
    if (raw.startsWith(QStringLiteral("file://"), Qt::CaseInsensitive)) {
        localPath = QUrl(raw).toLocalFile();
    }
    if (localPath.isEmpty() || !QFileInfo::exists(localPath)) return false;

    QImageReader reader(localPath);
    reader.setAutoTransform(true);
    QImage img = reader.read();
    if (img.isNull()) return false;

    return setClipboardQImage(img);
}

bool Sys::copyImageDataToClipboard(const QVariant &imageVariant) {
    QImage img = imageVariant.value<QImage>();
    return setClipboardQImage(img);
}

namespace {
QPointer<QQmlEngine> s_qmlEngine;

class TintedIconProvider : public QQuickImageProvider {
public:
    TintedIconProvider()
        : QQuickImageProvider(QQuickImageProvider::Image)
        , m_manifestDir(qEnvironmentVariable("NOTAS_MANIFEST_DIR"))
        , m_devMode(qEnvironmentVariable("NOTAS_DEV") == QLatin1String("1"))
    {}

    QImage requestImage(const QString &id, QSize *size, const QSize &requestedSize) override {
        const int slashIdx = id.indexOf(QLatin1Char('/'));
        if (slashIdx <= 0 || slashIdx + 1 >= id.size()) {
            return QImage();
        }
        const QString hexToken = id.left(slashIdx);
        const QString relName = id.mid(slashIdx + 1);
        if (relName.isEmpty() || relName.contains(QStringLiteral("..")) || relName.startsWith(QLatin1Char('/'))) {
            return QImage();
        }

        QColor tint(QLatin1Char('#') + hexToken);
        if (!tint.isValid()) {
            tint = QColor(Qt::white);
        }

        QString iconPath;
        if (m_devMode && !m_manifestDir.isEmpty()) {
            const QString devPath = m_manifestDir + QStringLiteral("/assets/icons/") + relName;
            if (QFile::exists(devPath)) {
                iconPath = devPath;
            }
        }
        if (iconPath.isEmpty()) {
            const QString qrcPath = QStringLiteral(":/qt/qml/Notas/assets/icons/") + relName;
            if (QFile::exists(qrcPath)) {
                iconPath = qrcPath;
            } else if (!m_manifestDir.isEmpty()) {
                const QString fallbackDev = m_manifestDir + QStringLiteral("/assets/icons/") + relName;
                if (QFile::exists(fallbackDev)) {
                    iconPath = fallbackDev;
                }
            }
        }
        if (iconPath.isEmpty()) {
            return QImage();
        }

        QSize targetSize = requestedSize;
        if (!targetSize.isValid() || targetSize.width() <= 0 || targetSize.height() <= 0) {
            targetSize = QSize(24, 24);
        }

        QImageReader reader(iconPath);
        reader.setScaledSize(targetSize);
        QImage img = reader.read();
        if (img.isNull()) {
            return QImage();
        }

        if (img.format() != QImage::Format_ARGB32_Premultiplied) {
            img = img.convertToFormat(QImage::Format_ARGB32_Premultiplied);
        }

        QPainter painter(&img);
        painter.setCompositionMode(QPainter::CompositionMode_SourceIn);
        painter.fillRect(img.rect(), tint);
        painter.end();

        if (size) {
            *size = img.size();
        }
        return img;
    }

private:
    QString m_manifestDir;
    bool m_devMode = false;
};
} // namespace

static QMutex s_h2Mutex;
static QSet<QString> s_http1FallbackHosts;

class NotesNetworkAccessManager : public QNetworkAccessManager {
public:
    explicit NotesNetworkAccessManager(QObject *parent = nullptr)
        : QNetworkAccessManager(parent) {}

protected:
    QNetworkReply *createRequest(Operation op,
                                 const QNetworkRequest &originalReq,
                                 QIODevice *outgoingData = nullptr) override {
        QNetworkRequest req(originalReq);
        const QString scheme = req.url().scheme().toLower();
        const bool isHttp = (scheme == QLatin1String("http") || scheme == QLatin1String("https"));

        if (isHttp && op == QNetworkAccessManager::GetOperation) {
            req.setAttribute(QNetworkRequest::CacheLoadControlAttribute, QNetworkRequest::PreferCache);
            req.setTransferTimeout(15000);
            if (!req.hasRawHeader("User-Agent")) {
                req.setRawHeader("User-Agent", QByteArrayLiteral("criperto-notes/0.4.8"));
            }

            const QString host = req.url().host().toLower();
            bool forceHttp1 = false;
            if (!host.isEmpty()) {
                QMutexLocker lock(&s_h2Mutex);
                forceHttp1 = s_http1FallbackHosts.contains(host);
            }
            if (forceHttp1) {
                req.setAttribute(QNetworkRequest::Http2AllowedAttribute, false);
            }

            QNetworkReply *reply = QNetworkAccessManager::createRequest(op, req, outgoingData);
            if (reply && !host.isEmpty() && !forceHttp1) {
                QObject::connect(reply, &QNetworkReply::finished, reply, [reply, host]() {
                    if (reply->attribute(QNetworkRequest::Http2WasUsedAttribute).toBool()) {
                        const auto err = reply->error();
                        if (err == QNetworkReply::ProtocolFailure
                            || err == QNetworkReply::RemoteHostClosedError
                            || err == QNetworkReply::TimeoutError) {
                            QMutexLocker lock(&s_h2Mutex);
                            s_http1FallbackHosts.insert(host);
                        }
                    }
                });
            }
            return reply;
        }

        return QNetworkAccessManager::createRequest(op, req, outgoingData);
    }
};

class NotesNetworkAccessManagerFactory : public QQmlNetworkAccessManagerFactory {
public:
    QNetworkAccessManager *create(QObject *parent) override {
        auto *manager = new NotesNetworkAccessManager(parent);
        const QString cacheDir = xdgCacheBaseDir() + QStringLiteral("/criperto-notes/net-cache");
        QDir().mkpath(cacheDir);
        auto *diskCache = new QNetworkDiskCache(manager);
        diskCache->setCacheDirectory(cacheDir);
        diskCache->setMaximumCacheSize(128LL * 1024LL * 1024LL);
        manager->setCache(diskCache);
        return manager;
    }
};

static NotesNetworkAccessManagerFactory s_networkFactory;

extern "C" void notas_configure_engine(void *engine_ptr) {
    auto *engine = static_cast<QQmlApplicationEngine *>(engine_ptr);
    if (!engine) return;
    s_qmlEngine = engine;
    engine->setNetworkAccessManagerFactory(&s_networkFactory);
    engine->addImageProvider(QStringLiteral("tinted"), new TintedIconProvider());
}

void Sys::releaseMemory(bool releaseWindowResources) {
    QQmlEngine *eng = s_qmlEngine.data();
    if (!eng) {
        eng = qmlEngine(this);
    }
    if (eng) {
        eng->collectGarbage();
        eng->trimComponentCache();
    }
    if (releaseWindowResources) {
        const auto windows = QGuiApplication::allWindows();
        for (QWindow *w : windows) {
            if (auto *qw = qobject_cast<QQuickWindow *>(w)) {
                if (!qw->isVisible()) {
                    qw->releaseResources();
                }
            }
        }
    }
#ifdef __GLIBC__
    malloc_trim(0);
#endif
}

static QString historyDirForNote(const QString &notePath) {
    if (notePath.isEmpty()) return QString();
    QFileInfo fi(notePath);
    QString absPath = fi.absoluteFilePath();
    QString stem = fi.baseName();
    if (stem.isEmpty()) stem = QStringLiteral("note");
    QString safeStem;
    for (const QChar &c : stem) {
        if (c.isLetterOrNumber() || c == QLatin1Char('_') || c == QLatin1Char('-')) {
            safeStem.append(c);
        } else {
            safeStem.append(QLatin1Char('_'));
        }
    }
    quint64 h = 0xcbf29ce484222325ULL;
    QByteArray bytes = absPath.toUtf8();
    for (int i = 0; i < bytes.size(); ++i) {
        h ^= static_cast<quint8>(bytes.at(i));
        h *= 0x100000001b3ULL;
    }
    quint32 folded = static_cast<quint32>((h >> 32) ^ (h & 0xffffffffULL));
    QString hashStr = QStringLiteral("%1").arg(folded, 8, 16, QLatin1Char('0'));
    QString folderName = safeStem + QLatin1Char('-') + hashStr;

    QString stateHome = qEnvironmentVariable("XDG_STATE_HOME");
    QString baseDir;
    if (!stateHome.isEmpty()) {
        QString pNew = stateHome + QStringLiteral("/criperto-notes/history");
        QString pLegacy = stateHome + QStringLiteral("/qs-notes/history");
        baseDir = (QDir(pLegacy).exists() && !QDir(pNew).exists()) ? pLegacy : pNew;
    } else {
        QString pNew = QDir::homePath() + QStringLiteral("/.local/state/criperto-notes/history");
        QString pLegacy = QDir::homePath() + QStringLiteral("/.local/state/qs-notes/history");
        baseDir = (QDir(pLegacy).exists() && !QDir(pNew).exists()) ? pLegacy : pNew;
    }
    return baseDir + QLatin1Char('/') + folderName;
}

QString Sys::loadHistoryUndo(const QString &notePath) const {
    QString dir = historyDirForNote(notePath);
    if (dir.isEmpty()) return QString();
    QFile f(dir + QStringLiteral("/undo.json"));
    if (!f.open(QIODevice::ReadOnly)) return QString();
    return QString::fromUtf8(f.readAll());
}

bool Sys::saveHistoryUndo(const QString &notePath, const QString &jsonData) const {
    QString dir = historyDirForNote(notePath);
    if (dir.isEmpty() || jsonData.isEmpty()) return false;
    QDir().mkpath(dir);
    QSaveFile sf(dir + QStringLiteral("/undo.json"));
    if (!sf.open(QIODevice::WriteOnly)) return false;
    sf.write(jsonData.toUtf8());
    return sf.commit();
}

extern "C" {
    char *notas_render_latex_svg(const char *latex, bool display, const char *color, double pt_size);
    char *notas_diff_lines(const char *text_a, const char *text_b);
    char *notas_diff_words(const char *line_a, const char *line_b);
    char *notas_detect_language(const char *text);
    char *notas_spell_list_json();
    char *notas_spell_check_batch(const char *langs_json, const char *words_json, const char *personal_path);
    void notas_spell_unload();
    char *notas_i18n_meta_json();
    char *notas_i18n_catalog_json(const char *code);
    void notas_free_string(char *ptr);
}

QJsonObject Sys::i18nMeta() const {
    char *resPtr = notas_i18n_meta_json();
    if (!resPtr) return QJsonObject();
    QByteArray jsonBytes(resPtr);
    notas_free_string(resPtr);
    QJsonDocument doc = QJsonDocument::fromJson(jsonBytes);
    return doc.isObject() ? doc.object() : QJsonObject();
}

QJsonObject Sys::i18nCatalog(const QString &code) const {
    QByteArray codeBytes = code.toUtf8();
    char *resPtr = notas_i18n_catalog_json(codeBytes.constData());
    if (!resPtr) return QJsonObject();
    QByteArray jsonBytes(resPtr);
    notas_free_string(resPtr);
    QJsonDocument doc = QJsonDocument::fromJson(jsonBytes);
    return doc.isObject() ? doc.object() : QJsonObject();
}

QString Sys::renderLatexSvg(const QString &latex, bool display, const QString &colorHex, double ptSize) const {
    if (latex.trimmed().isEmpty()) return QString();

    static QHash<QString, QString> s_latexCache;
    static QStringList s_cacheKeys;
    const int MAX_CACHE_SIZE = 256;

    QString effectiveColor = colorHex.trimmed();
    if (effectiveColor.isEmpty()) {
        effectiveColor = QStringLiteral("#ffffff");
    }

    QString cacheKey = QStringLiteral("%1|%2|%3|%4")
        .arg(latex)
        .arg(display ? 1 : 0)
        .arg(effectiveColor)
        .arg(QString::number(ptSize, 'f', 1));

    if (s_latexCache.contains(cacheKey)) {
        return s_latexCache.value(cacheKey);
    }

    QByteArray latexBytes = latex.toUtf8();
    QByteArray colorBytes = effectiveColor.toUtf8();
    const char *colPtr = colorBytes.constData();

    char *resPtr = notas_render_latex_svg(latexBytes.constData(), display, colPtr, ptSize);
    if (!resPtr) {
        return QStringLiteral("ERROR:Error desconocido al renderizar fórmula LaTeX");
    }

    QString svgResult = QString::fromUtf8(resPtr);
    notas_free_string(resPtr);

    if (s_cacheKeys.size() >= MAX_CACHE_SIZE) {
        QString oldKey = s_cacheKeys.takeFirst();
        s_latexCache.remove(oldKey);
    }
    s_cacheKeys.append(cacheKey);
    s_latexCache.insert(cacheKey, svgResult);

    return svgResult;
}

QJsonArray Sys::diffLines(const QString &textA, const QString &textB) const {
    QByteArray bytesA = textA.toUtf8();
    QByteArray bytesB = textB.toUtf8();
    char *resPtr = notas_diff_lines(bytesA.constData(), bytesB.constData());
    if (!resPtr) return QJsonArray();

    QByteArray jsonBytes(resPtr);
    notas_free_string(resPtr);

    QJsonDocument doc = QJsonDocument::fromJson(jsonBytes);
    if (doc.isArray()) {
        return doc.array();
    }
    return QJsonArray();
}

QJsonArray Sys::diffWords(const QString &lineA, const QString &lineB) const {
    QByteArray bytesA = lineA.toUtf8();
    QByteArray bytesB = lineB.toUtf8();
    char *resPtr = notas_diff_words(bytesA.constData(), bytesB.constData());
    if (!resPtr) return QJsonArray();

    QByteArray jsonBytes(resPtr);
    notas_free_string(resPtr);

    QJsonDocument doc = QJsonDocument::fromJson(jsonBytes);
    if (doc.isArray()) {
        return doc.array();
    }
    return QJsonArray();
}

QString Sys::detectLanguage(const QString &text) const {
    if (text.trimmed().length() < 8) return QString();
    QByteArray bytes = text.toUtf8();
    char *resPtr = notas_detect_language(bytes.constData());
    if (!resPtr) return QString();

    QString lang = QString::fromUtf8(resPtr);
    notas_free_string(resPtr);
    return lang;
}

QVariantMap Sys::imageDimensions(const QString &path) const {
    QVariantMap result;
    result.insert(QStringLiteral("valid"), false);
    result.insert(QStringLiteral("width"), 0);
    result.insert(QStringLiteral("height"), 0);
    if (path.isEmpty()) return result;
    QString localPath = path;
    if (localPath.startsWith(QStringLiteral("file://"))) {
        localPath = QUrl(localPath).toLocalFile();
    }
    if (!QFileInfo::exists(localPath)) return result;
    QImageReader reader(localPath);
    QSize sz = reader.size();
    if (sz.isValid() && sz.width() > 0 && sz.height() > 0) {
        result.insert(QStringLiteral("valid"), true);
        result.insert(QStringLiteral("width"), sz.width());
        result.insert(QStringLiteral("height"), sz.height());
    }
    return result;
}

QJsonObject Sys::indexNotes(const QString &notesDirStr) const {
    QJsonObject root;
    QJsonArray notesArr;
    QJsonObject imagesObj;

    QDir dir(notesDirStr);
    if (!dir.exists()) {
        root[QStringLiteral("ok")] = false;
        root[QStringLiteral("notes")] = notesArr;
        root[QStringLiteral("images")] = imagesObj;
        return root;
    }

    const QString cleanRootDir = QDir::cleanPath(dir.absolutePath());
    QDirIterator it(notesDirStr, QDir::Files | QDir::NoDotAndDotDot, QDirIterator::Subdirectories);
    while (it.hasNext()) {
        it.next();
        QFileInfo fi = it.fileInfo();
        QString path = fi.absoluteFilePath();
        QString relPath = dir.relativeFilePath(path);

        if (relPath.startsWith(QStringLiteral(".")) || relPath.contains(QStringLiteral("/."))) {
            continue;
        }

        QString ext = fi.suffix().toLower();
        if (ext == "md" || ext == "txt") {
            QJsonObject meta;
            QString slug = relPath;
            if (slug.endsWith(QStringLiteral(".md")) || slug.endsWith(QStringLiteral(".txt"))) {
                slug.chop(fi.suffix().length() + 1);
            }
            meta[QStringLiteral("key")] = relPath;
            meta[QStringLiteral("slug")] = slug;
            meta[QStringLiteral("id")] = slug;
            meta[QStringLiteral("fileName")] = relPath;
            meta[QStringLiteral("filePath")] = path;
            meta[QStringLiteral("fileModified")] = fi.lastModified().toString(Qt::ISODate);
            meta[QStringLiteral("mtime")] = static_cast<double>(fi.lastModified().toMSecsSinceEpoch());
            meta[QStringLiteral("size")] = static_cast<qint64>(fi.size());

            const QString fileDir = QDir::cleanPath(fi.absolutePath());
            bool isFolder = (fileDir != cleanRootDir) && (fi.fileName().startsWith(QStringLiteral("index.")) || fi.dir().dirName() == fi.baseName());
            meta[QStringLiteral("isFolderNote")] = isFolder;
            meta[QStringLiteral("baseFolder")] = fi.absolutePath();

            QFile nf(path);
            QString title = fi.baseName();
            QString subtitle;
            QJsonArray tags;
            bool pinned = false;
            QString color;
            QJsonArray previewImgs;

            if (nf.open(QIODevice::ReadOnly | QIODevice::Text)) {
                QTextStream nIn(&nf);
                QString line = nIn.readLine();
                if (line.trimmed() == QStringLiteral("---")) {
                    while (!nIn.atEnd()) {
                        line = nIn.readLine();
                        if (line.trimmed() == QStringLiteral("---")) break;
                        int colon = line.indexOf(':');
                        if (colon != -1) {
                            QString k = line.left(colon).trimmed().toLower();
                            QString v = line.mid(colon + 1).trimmed();
                            if (k == "title" && !v.isEmpty()) title = v.remove('"');
                            else if (k == "subtitle" && !v.isEmpty()) subtitle = v.remove('"');
                            else if (k == "pinned") pinned = (v.toLower() == "true");
                            else if (k == "color") color = v.remove('"');
                            else if (k == "tags") {
                                QString raw = v.remove('[').remove(']').remove('"');
                                const auto parts = raw.split(',', Qt::SkipEmptyParts);
                                for (const auto &p : parts) tags.append(p.trimmed());
                            }
                        }
                    }
                }
                if (title == fi.baseName()) {
                    while (!nIn.atEnd()) {
                        line = nIn.readLine().trimmed();
                        if (line.startsWith(QStringLiteral("# "))) {
                            title = line.mid(2).trimmed();
                            break;
                        }
                    }
                }
                nf.close();
            }

            meta[QStringLiteral("title")] = title;
            meta[QStringLiteral("subtitle")] = subtitle;
            meta[QStringLiteral("tags")] = tags;
            meta[QStringLiteral("pinned")] = pinned;
            meta[QStringLiteral("color")] = color;
            meta[QStringLiteral("previewImages")] = previewImgs;

            notesArr.append(meta);
        } else if (ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "webp" || ext == "gif" || ext == "bmp") {
            QImageReader reader(path);
            QSize sz = reader.size();
            if (sz.isValid()) {
                QJsonObject dims;
                dims[QStringLiteral("width")] = sz.width();
                dims[QStringLiteral("height")] = sz.height();
                imagesObj[relPath] = dims;
            }
        }
    }

    root[QStringLiteral("ok")] = true;
    root[QStringLiteral("notes")] = notesArr;
    root[QStringLiteral("images")] = imagesObj;
    return root;
}

// ═════════════════════════════════════════════════════════════════════════════
// 5. ConfigBackend Implementation
// ═════════════════════════════════════════════════════════════════════════════

ConfigBackend::ConfigBackend(QObject *parent)
    : QObject(parent)
{
    m_notasDir = QStringLiteral("$XDG_DOCUMENTS_DIR/notes");
    if (!QFile::exists(resolveCacheFile(QStringLiteral("wal/colors.json")))) {
        m_themeMode = QStringLiteral("qt");
    }

    m_saveTimer = new QTimer(this);
    m_saveTimer->setSingleShot(true);
    m_saveTimer->setInterval(250);
    connect(m_saveTimer, &QTimer::timeout, this, &ConfigBackend::save);

    m_qsDebounceTimer = new QTimer(this);
    m_qsDebounceTimer->setSingleShot(true);
    m_qsDebounceTimer->setInterval(120);
    connect(m_qsDebounceTimer, &QTimer::timeout, this, [this]() {
        emit hasQuickshellConfigChanged();
        if (auto *sys = Sys::instance()) {
            emit sys->quickshellConfigChanged();
        }
        if (hasQuickshellConfig()) {
            loadQuickshellConfig();
        }
        setupQuickshellWatcher();
    });

    load();

    if (hasQuickshellConfig()) {
        loadQuickshellConfig();
        setupQuickshellWatcher();
    }
}

ConfigBackend::~ConfigBackend() {
    if (m_saveTimer && m_saveTimer->isActive()) {
        m_saveTimer->stop();
        save();
    }
}

static bool extractLuaTableBool(const QString &filePath, const QString &tableName, const QString &keyName, bool defaultVal) {
    QFile file(filePath);
    if (!file.open(QIODevice::ReadOnly | QIODevice::Text)) return defaultVal;
    QTextStream in(&file);
    QString content = in.readAll();
    file.close();

    int idx = content.indexOf(QRegularExpression(QStringLiteral("\\b") + tableName + QStringLiteral("\\s*=\\s*\\{")));
    if (idx == -1) return defaultVal;

    int openBrace = content.indexOf('{', idx);
    if (openBrace == -1) return defaultVal;

    int depth = 0;
    int closeBrace = -1;
    for (int i = openBrace; i < content.length(); ++i) {
        if (content[i] == '{') {
            depth++;
        } else if (content[i] == '}') {
            depth--;
            if (depth == 0) {
                closeBrace = i;
                break;
            }
        }
    }
    if (closeBrace == -1) closeBrace = content.length();

    QString block = content.mid(openBrace + 1, closeBrace - openBrace - 1);
    QRegularExpression keyRegex(QStringLiteral("\\b") + keyName + QStringLiteral("\\s*=\\s*(true|false)"), QRegularExpression::CaseInsensitiveOption);
    auto keyMatch = keyRegex.match(block);
    if (keyMatch.hasMatch()) {
        return keyMatch.captured(1).compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0;
    }
    return defaultVal;
}

bool ConfigBackend::hasQuickshellConfig() const {
    if (isForcedNoSyncConfigured()) {
        return false;
    }
    if (!m_syncWithQuickshell) {
        return false;
    }
    return hasAnyQuickshellConfigFiles();
}

void ConfigBackend::setSyncWithQuickshell(bool val) {
    if (m_syncWithQuickshell == val) return;
    m_syncWithQuickshell = val;
    emit syncWithQuickshellChanged();
    emit hasQuickshellConfigChanged();
    if (hasQuickshellConfig()) {
        loadQuickshellConfig();
        setupQuickshellWatcher();
    } else {
        if (m_qsWatcher) {
            delete m_qsWatcher;
            m_qsWatcher = nullptr;
        }
        load();
    }
    scheduleSave();
}

void ConfigBackend::loadQuickshellConfig() {
    const QString home = QDir::homePath();
    bool changedOpacity = false;
    bool changedScrollbars = false;
    bool changedThemeMode = false;
    bool changedCustomTheme = false;
    bool changedLightMode = false;
    bool changedNotesDir = false;
    bool changedPreviews = false;
    bool changedCycle = false;
    bool changedCardsPerRow = false;
    bool changedImportMode = false;
    bool changedExternalMode = false;
    bool changedCloseAction = false;
    bool changedDisableExtAutoSave = false;
    bool changedZoom = false;
    bool changedSpellMode = false;
    bool changedSpellPrimary = false;
    bool changedSpellDisabled = false;
    bool changedIgnoreUpper = false;
    bool changedIgnoreDigits = false;
    bool changedAutoDetectLang = false;
    bool changedBlur = false;
    bool changedAnimations = false;
    bool changedFontScale = false;
    bool changedLanguage = false;

    // 1. General config
    QFile genFile(resolveQuickshellConfigFile(QStringLiteral("general.conf")));
    if (genFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&genFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("panelOpacity")) {
                int op = qBound(20, v.toInt(), 100);
                if (m_panelOpacity != op) {
                    m_panelOpacity = op;
                    changedOpacity = true;
                }
            } else if (k == QStringLiteral("hideScrollbars")) {
                bool hs = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_hideScrollbars != hs) {
                    m_hideScrollbars = hs;
                    changedScrollbars = true;
                }
            } else if (k == QStringLiteral("animationsEnabled") || k == QStringLiteral("animations")) {
                bool ae = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_animationsEnabled != ae) {
                    m_animationsEnabled = ae;
                    changedAnimations = true;
                }
            } else if (k == QStringLiteral("blurEnabled") || k == QStringLiteral("blur")) {
                bool be = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_blurEnabled != be) {
                    m_blurEnabled = be;
                    changedBlur = true;
                }
            }
        }
        genFile.close();
    }

    // 2. Theme config
    QFile themeFile(resolveQuickshellConfigFile(QStringLiteral("theme.conf")));
    if (themeFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        bool seenUseWal = false;
        bool useWal = true;
        QString activePreset;
        QTextStream in(&themeFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("useWallpaperColor")) {
                seenUseWal = true;
                useWal = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
            } else if (k == QStringLiteral("activePreset")) {
                activePreset = v;
            } else if (k == QStringLiteral("customThemeName")) {
                if (!v.isEmpty() && m_customThemeName != v) {
                    m_customThemeName = v;
                    changedCustomTheme = true;
                }
            } else if (k == QStringLiteral("lightMode")) {
                bool lm = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_lightMode != lm) {
                    m_lightMode = lm;
                    changedLightMode = true;
                }
            }
        }
        themeFile.close();
        if (seenUseWal) {
            const bool hasWalJson = QFile::exists(resolveCacheFile(QStringLiteral("wal/colors.json")));
            const QString mode = (useWal || (!activePreset.isEmpty() && hasWalJson))
                ? QStringLiteral("pywal")
                : QStringLiteral("custom");
            if (m_themeMode != mode) {
                m_themeMode = mode;
                changedThemeMode = true;
            }
        }
    }

    // 3. Notes config
    QFile notesFile(resolveQuickshellConfigFile(QStringLiteral("notes.conf")));
    if (notesFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&notesFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("notesDir")) {
                QString expanded = v;
                if (expanded.contains(QStringLiteral("$HOME"))) {
                    expanded.replace(QStringLiteral("$HOME"), home);
                }
                if (expanded.contains(QStringLiteral("$XDG_DOCUMENTS_DIR"))) {
                    QString docs = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
                    if (docs.isEmpty()) docs = home + QStringLiteral("/Documentos");
                    expanded.replace(QStringLiteral("$XDG_DOCUMENTS_DIR"), docs);
                }
                if (expanded.startsWith(QStringLiteral("~/"))) {
                    expanded = home + expanded.mid(1);
                }
                if (!expanded.isEmpty() && m_notasDir != expanded) {
                    m_notasDir = expanded;
                    changedNotesDir = true;
                }
            } else if (k == QStringLiteral("showImagePreviews")) {
                bool sp = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_showImagePreviews != sp) {
                    m_showImagePreviews = sp;
                    changedPreviews = true;
                }
            } else if (k == QStringLiteral("cyclePreviewImages")) {
                bool cp = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_cyclePreviewImages != cp) {
                    m_cyclePreviewImages = cp;
                    changedCycle = true;
                }
            } else if (k == QStringLiteral("cardsPerRow")) {
                int cpr = qBound(2, v.toInt(), 5);
                if (m_cardsPerRow != cpr) {
                    m_cardsPerRow = cpr;
                    changedCardsPerRow = true;
                }
            } else if (k == QStringLiteral("importMode")) {
                if (!v.isEmpty() && m_importMode != v) {
                    m_importMode = v;
                    changedImportMode = true;
                }
            } else if (k == QStringLiteral("externalFileOpenMode")) {
                if (!v.isEmpty() && m_externalFileOpenMode != v) {
                    m_externalFileOpenMode = v;
                    changedExternalMode = true;
                }
            } else if (k == QStringLiteral("previewCloseAction")) {
                if (!v.isEmpty() && m_previewCloseAction != v) {
                    m_previewCloseAction = v;
                    changedCloseAction = true;
                }
            } else if (k == QStringLiteral("disableExternalAutoSave")) {
                bool b = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_disableExternalAutoSave != b) {
                    m_disableExternalAutoSave = b;
                    changedDisableExtAutoSave = true;
                }
            } else if (k == QStringLiteral("editorZoom")) {
                int z = qBound(50, v.toInt(), 300);
                if (z > 0 && m_editorZoom != z) {
                    m_editorZoom = z;
                    changedZoom = true;
                }
            } else if (k == QStringLiteral("spellcheckMode")) {
                if (!v.isEmpty() && m_spellcheckMode != v) {
                    m_spellcheckMode = v;
                    changedSpellMode = true;
                }
            }
        }
        notesFile.close();
    }

    // 4. Hyprland Lua settings (blur & animations)
    const QString userSettingsLua = resolveConfigFile(QStringLiteral("hypr/user_settings.lua"));
    const QString themeLua = resolveConfigFile(QStringLiteral("hypr/theme.lua"));

    if (QFile::exists(userSettingsLua) || QFile::exists(themeLua)) {
        bool hyprBlur = true;
        if (QFile::exists(userSettingsLua)) {
            hyprBlur = extractLuaTableBool(userSettingsLua, QStringLiteral("blur"), QStringLiteral("enabled"), true);
        } else if (QFile::exists(themeLua)) {
            hyprBlur = extractLuaTableBool(themeLua, QStringLiteral("blur"), QStringLiteral("enabled"), true);
        }
        if (m_blurEnabled != hyprBlur) {
            m_blurEnabled = hyprBlur;
            changedBlur = true;
        }

        bool hyprAnim = true;
        if (QFile::exists(userSettingsLua)) {
            hyprAnim = extractLuaTableBool(userSettingsLua, QStringLiteral("animations"), QStringLiteral("enabled"), true);
        } else if (QFile::exists(themeLua)) {
            hyprAnim = extractLuaTableBool(themeLua, QStringLiteral("animations"), QStringLiteral("enabled"), true);
        }
        if (m_animationsEnabled != hyprAnim) {
            m_animationsEnabled = hyprAnim;
            changedAnimations = true;
        }
    }

    // 5. Quickshell font config (fontSizeScale)
    QFile fontFile(resolveQuickshellConfigFile(QStringLiteral("font.conf")));
    if (fontFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&fontFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("fontSizeScale")) {
                bool ok = false;
                double sc = v.toDouble(&ok);
                if (ok && sc >= 0.5 && sc <= 2.5) {
                    double clamped = qBound(0.85, sc, 1.35);
                    if (!qFuzzyCompare(m_fontSizeScale, clamped)) {
                        m_fontSizeScale = clamped;
                        changedFontScale = true;
                    }
                }
            }
        }
        fontFile.close();
    }

    // 6. CripertoShell i18n config (language)
    QFile i18nFile(resolveQuickshellConfigFile(QStringLiteral("i18n.conf")));
    if (i18nFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&i18nFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("language") && !v.isEmpty()) {
                QString normalized = v;
                if (normalized.compare(QStringLiteral("es_ar"), Qt::CaseInsensitive) == 0) normalized = QStringLiteral("es_AR");
                else if (normalized.compare(QStringLiteral("es_es"), Qt::CaseInsensitive) == 0) normalized = QStringLiteral("es_ES");
                if (m_language != normalized) {
                    m_language = normalized;
                    changedLanguage = true;
                }
            }
        }
        i18nFile.close();
    }

    // 7. CripertoShell spellcheck config
    QFile spellFile(resolveQuickshellConfigFile(QStringLiteral("spellcheck.conf")));
    if (spellFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&spellFile);
        while (!in.atEnd()) {
            QString line = in.readLine().trimmed();
            if (line.isEmpty() || line.startsWith('#') || line.startsWith(';')) continue;
            int eq = line.indexOf('=');
            if (eq == -1) continue;
            QString k = line.left(eq).trimmed();
            QString v = line.mid(eq + 1).trimmed();
            if (k == QStringLiteral("primaryLanguage") && m_primarySpellLanguage != v) {
                m_primarySpellLanguage = v;
                changedSpellPrimary = true;
            } else if (k == QStringLiteral("disabledLanguages") && m_disabledSpellLanguages != v) {
                m_disabledSpellLanguages = v;
                changedSpellDisabled = true;
            } else if (k == QStringLiteral("ignoreUppercase")) {
                bool b = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_ignoreUppercase != b) { m_ignoreUppercase = b; changedIgnoreUpper = true; }
            } else if (k == QStringLiteral("ignoreWithDigits")) {
                bool b = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_ignoreWithDigits != b) { m_ignoreWithDigits = b; changedIgnoreDigits = true; }
            } else if (k == QStringLiteral("autoDetectParagraphLanguage")) {
                bool b = (v.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0);
                if (m_autoDetectParagraphLanguage != b) { m_autoDetectParagraphLanguage = b; changedAutoDetectLang = true; }
            }
        }
        spellFile.close();
    }

    if (changedOpacity) emit panelOpacityChanged();
    if (changedScrollbars) emit hideScrollbarsChanged();
    if (changedBlur) emit blurEnabledChanged();
    if (changedAnimations) emit animationsEnabledChanged();
    if (changedFontScale) emit fontSizeScaleChanged();
    if (changedThemeMode) emit themeModeChanged();
    if (changedCustomTheme) emit customThemeNameChanged();
    if (changedLightMode) emit lightModeChanged();
    if (changedNotesDir) emit notasDirChanged();
    if (changedPreviews) emit showImagePreviewsChanged();
    if (changedCycle) emit cyclePreviewImagesChanged();
    if (changedCardsPerRow) emit cardsPerRowChanged();
    if (changedImportMode) emit importModeChanged();
    if (changedExternalMode) emit externalFileOpenModeChanged();
    if (changedCloseAction) emit previewCloseActionChanged();
    if (changedDisableExtAutoSave) emit disableExternalAutoSaveChanged();
    if (changedZoom) emit editorZoomChanged();
    if (changedSpellMode) emit spellcheckModeChanged();
    if (changedSpellPrimary) emit primarySpellLanguageChanged();
    if (changedSpellDisabled) emit disabledSpellLanguagesChanged();
    if (changedIgnoreUpper) emit ignoreUppercaseChanged();
    if (changedIgnoreDigits) emit ignoreWithDigitsChanged();
    if (changedAutoDetectLang) emit autoDetectParagraphLanguageChanged();
    if (changedLanguage) emit languageChanged();
}

void ConfigBackend::setupQuickshellWatcher() {
    if (!m_qsWatcher) {
        m_qsWatcher = new QFileSystemWatcher(this);
        connect(m_qsWatcher, &QFileSystemWatcher::fileChanged, this, [this]() {
            if (m_qsDebounceTimer) m_qsDebounceTimer->start();
        });
        connect(m_qsWatcher, &QFileSystemWatcher::directoryChanged, this, [this]() {
            if (m_qsDebounceTimer) m_qsDebounceTimer->start();
        });
    }

    const QStringList qsPaths = {
        resolveQuickshellConfigFile(QStringLiteral("general.conf")),
        resolveQuickshellConfigFile(QStringLiteral("theme.conf")),
        resolveQuickshellConfigFile(QStringLiteral("notes.conf")),
        resolveQuickshellConfigFile(QStringLiteral("font.conf")),
        resolveQuickshellConfigFile(QStringLiteral("i18n.conf")),
        resolveQuickshellConfigFile(QStringLiteral("spellcheck.conf")),
        resolveConfigFile(QStringLiteral("hypr/user_settings.lua")),
        resolveConfigFile(QStringLiteral("hypr/theme.lua")),
        resolveConfigFile(QStringLiteral("cripertoshell")),
        resolveConfigFile(QStringLiteral("quickshell/config")),
        resolveConfigFile(QStringLiteral("quickshell/CripertoShell/config")),
        resolveConfigFile(QStringLiteral("hypr"))
    };
    const QStringList watchedFiles = m_qsWatcher->files();
    const QStringList watchedDirs = m_qsWatcher->directories();
    QSet<QString> current;
    current.reserve(watchedFiles.size() + watchedDirs.size());
    for (const QString &f : watchedFiles) {
        current.insert(f);
    }
    for (const QString &d : watchedDirs) {
        current.insert(d);
    }
    for (const auto &p : qsPaths) {
        if (QFileInfo::exists(p) && !current.contains(p)) {
            m_qsWatcher->addPath(p);
        }
    }
}

QString ConfigBackend::configFilePath() const {
    return xdgConfigBaseDir() + QStringLiteral("/criperto-notes/config.json");
}

QString ConfigBackend::legacyConfigFilePath() const {
    return resolveQuickshellConfigFile(QStringLiteral("notes.conf"));
}

void ConfigBackend::scheduleSave() {
    if (m_saveTimer) {
        m_saveTimer->start();
    }
}

void ConfigBackend::setNotasDir(const QString &val) {
    if (m_notasDir == val) return;
    m_notasDir = val;
    emit notasDirChanged();
    scheduleSave();
}

QString ConfigBackend::resolvedNotasDir() const {
    QString p = m_notasDir.trimmed();
    if (p.isEmpty()) p = QStringLiteral("$XDG_DOCUMENTS_DIR/notes");
    const QString home = QDir::homePath();
    if (p == QStringLiteral("~")) return home;
    if (p.startsWith(QStringLiteral("~/"))) p = home + p.mid(1);
    p.replace(QStringLiteral("$HOME"), home);
    QString docs = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    if (docs.isEmpty()) docs = home + QStringLiteral("/Documentos");
    p.replace(QStringLiteral("$XDG_DOCUMENTS_DIR"), docs);
    if (p.length() > 1 && p.endsWith('/')) p.chop(1);
    return p;
}

QString ConfigBackend::windowControlsMode() const {
    const QString cli = QString::fromUtf8(qgetenv("NOTAS_WINDOW_CONTROLS")).trimmed().toLower();
    if (!cli.isEmpty()) {
        return cli;
    }
    return m_windowControlsMode;
}

void ConfigBackend::setWindowControlsMode(const QString &val) {
    if (m_windowControlsMode == val) return;
    m_windowControlsMode = val;
    emit windowControlsModeChanged();
    scheduleSave();
}

void ConfigBackend::setEditorFontSize(int val) {
    if (m_editorFontSize == val) return;
    m_editorFontSize = val;
    emit editorFontSizeChanged();
    scheduleSave();
}

void ConfigBackend::setEditorZoom(int val) {
    if (m_editorZoom == val) return;
    m_editorZoom = val;
    emit editorZoomChanged();
    scheduleSave();
}

void ConfigBackend::setShowImagePreviews(bool val) {
    if (m_showImagePreviews == val) return;
    m_showImagePreviews = val;
    emit showImagePreviewsChanged();
    scheduleSave();
}

void ConfigBackend::setCyclePreviewImages(bool val) {
    if (m_cyclePreviewImages == val) return;
    m_cyclePreviewImages = val;
    emit cyclePreviewImagesChanged();
    scheduleSave();
}

void ConfigBackend::setBlurEnabled(bool val) {
    if (m_blurEnabled == val) return;
    m_blurEnabled = val;
    emit blurEnabledChanged();
    scheduleSave();
}

void ConfigBackend::setLanguage(const QString &val) {
    if (m_language == val) return;
    m_language = val;
    emit languageChanged();
    scheduleSave();
}

void ConfigBackend::setSpellCheckEnabled(bool val) {
    if (m_spellCheckEnabled == val) return;
    m_spellCheckEnabled = val;
    emit spellCheckEnabledChanged();
    scheduleSave();
}

void ConfigBackend::setSpellCheckLanguage(const QString &val) {
    if (m_spellCheckLanguage == val) return;
    m_spellCheckLanguage = val;
    emit spellCheckLanguageChanged();
    scheduleSave();
}

void ConfigBackend::setThemeMode(const QString &val) {
    if (m_themeMode == val) return;
    m_themeMode = val;
    emit themeModeChanged();
    scheduleSave();
}

void ConfigBackend::setHideScrollbars(bool val) {
    if (m_hideScrollbars == val) return;
    m_hideScrollbars = val;
    emit hideScrollbarsChanged();
    scheduleSave();
}

void ConfigBackend::setCardsPerRow(int val) {
    int clamped = qBound(2, val, 5);
    if (m_cardsPerRow == clamped) return;
    m_cardsPerRow = clamped;
    emit cardsPerRowChanged();
    scheduleSave();
}

void ConfigBackend::setImportMode(const QString &val) {
    if (m_importMode == val) return;
    m_importMode = val;
    emit importModeChanged();
    scheduleSave();
}

void ConfigBackend::setExternalFileOpenMode(const QString &val) {
    if (m_externalFileOpenMode == val) return;
    m_externalFileOpenMode = val;
    emit externalFileOpenModeChanged();
    scheduleSave();
}

void ConfigBackend::setPreviewCloseAction(const QString &val) {
    if (m_previewCloseAction == val) return;
    m_previewCloseAction = val;
    emit previewCloseActionChanged();
    scheduleSave();
}

void ConfigBackend::setSpellcheckMode(const QString &val) {
    if (m_spellcheckMode == val) return;
    m_spellcheckMode = val;
    emit spellcheckModeChanged();
    scheduleSave();
}

void ConfigBackend::setDisabledSpellLanguages(const QString &val) {
    if (m_disabledSpellLanguages == val) return;
    m_disabledSpellLanguages = val;
    emit disabledSpellLanguagesChanged();
    scheduleSave();
}

void ConfigBackend::setPrimarySpellLanguage(const QString &val) {
    if (m_primarySpellLanguage == val) return;
    m_primarySpellLanguage = val;
    emit primarySpellLanguageChanged();
    scheduleSave();
}

void ConfigBackend::setIgnoreUppercase(bool val) {
    if (m_ignoreUppercase == val) return;
    m_ignoreUppercase = val;
    emit ignoreUppercaseChanged();
    scheduleSave();
}

void ConfigBackend::setIgnoreWithDigits(bool val) {
    if (m_ignoreWithDigits == val) return;
    m_ignoreWithDigits = val;
    emit ignoreWithDigitsChanged();
    scheduleSave();
}

void ConfigBackend::setAutoDetectParagraphLanguage(bool val) {
    if (m_autoDetectParagraphLanguage == val) return;
    m_autoDetectParagraphLanguage = val;
    emit autoDetectParagraphLanguageChanged();
    scheduleSave();
}

void ConfigBackend::setPanelOpacity(int val) {
    int clamped = qBound(20, val, 100);
    if (m_panelOpacity == clamped) return;
    m_panelOpacity = clamped;
    emit panelOpacityChanged();
    scheduleSave();
}

void ConfigBackend::setAnimationsEnabled(bool val) {
    if (m_animationsEnabled == val) return;
    m_animationsEnabled = val;
    emit animationsEnabledChanged();
    scheduleSave();
}

void ConfigBackend::setFontSizeScale(double val) {
    double clamped = qBound(0.85, val, 1.35);
    if (qFuzzyCompare(m_fontSizeScale, clamped)) return;
    m_fontSizeScale = clamped;
    emit fontSizeScaleChanged();
    scheduleSave();
}

void ConfigBackend::setUiScale(double val) {
    double clamped = qBound(0.75, val, 2.0);
    if (qFuzzyCompare(m_uiScale, clamped)) return;
    m_uiScale = clamped;
    emit uiScaleChanged();
    scheduleSave();
}

void ConfigBackend::setCustomThemeName(const QString &val) {
    if (m_customThemeName == val || val.isEmpty()) return;
    m_customThemeName = val;
    emit customThemeNameChanged();
    scheduleSave();
}

void ConfigBackend::setLightMode(bool val) {
    if (m_lightMode == val) return;
    m_lightMode = val;
    emit lightModeChanged();
    scheduleSave();
}

void ConfigBackend::setVersionHistoryEnabled(bool val) {
    if (m_versionHistoryEnabled == val) return;
    m_versionHistoryEnabled = val;
    emit versionHistoryEnabledChanged();
    scheduleSave();
}

void ConfigBackend::setVersionHistoryMax(int val) {
    int bounded = qBound(10, val, 200);
    if (m_versionHistoryMax == bounded) return;
    m_versionHistoryMax = bounded;
    emit versionHistoryMaxChanged();
    scheduleSave();
}

void ConfigBackend::setVersionHistoryMaxMb(int val) {
    int bounded = qBound(1, val, 100);
    if (m_versionHistoryMaxMb == bounded) return;
    m_versionHistoryMaxMb = bounded;
    emit versionHistoryMaxMbChanged();
    scheduleSave();
}

void ConfigBackend::setPersistUndo(bool val) {
    if (m_persistUndo == val) return;
    m_persistUndo = val;
    emit persistUndoChanged();
    scheduleSave();
}

void ConfigBackend::setShowSourceModeButton(bool val) {
    if (m_showSourceModeButton == val) return;
    m_showSourceModeButton = val;
    emit showSourceModeButtonChanged();
    scheduleSave();
}

void ConfigBackend::setAutoClosePairs(bool val) {
    if (m_autoClosePairs == val) return;
    m_autoClosePairs = val;
    emit autoClosePairsChanged();
    scheduleSave();
}

void ConfigBackend::setDisableExternalAutoSave(bool val) {
    if (m_disableExternalAutoSave == val) return;
    m_disableExternalAutoSave = val;
    emit disableExternalAutoSaveChanged();
    scheduleSave();
}

void ConfigBackend::load() {
    const bool hasPywal = QFile::exists(resolveCacheFile(QStringLiteral("wal/colors.json")));
    QString path = configFilePath();
    if (QFile::exists(path)) {
        QFile file(path);
        if (file.open(QIODevice::ReadOnly | QIODevice::Text)) {
            QJsonDocument doc = QJsonDocument::fromJson(file.readAll());
            if (doc.isObject()) {
                QJsonObject obj = doc.object();
                if (obj.contains("notasDir")) {
                    QString nd = obj["notasDir"].toString().trimmed();
                    if (!nd.isEmpty()) m_notasDir = nd;
                }
                if (obj.contains("editorFontSize")) m_editorFontSize = obj["editorFontSize"].toInt(16);
                if (obj.contains("editorZoom")) m_editorZoom = obj["editorZoom"].toInt(100);
                if (obj.contains("showImagePreviews")) m_showImagePreviews = obj["showImagePreviews"].toBool(true);
                if (obj.contains("cyclePreviewImages")) m_cyclePreviewImages = obj["cyclePreviewImages"].toBool(true);
                if (obj.contains("blurEnabled")) m_blurEnabled = obj["blurEnabled"].toBool(true);
                if (obj.contains("language")) m_language = obj["language"].toString("auto");
                if (obj.contains("spellCheckEnabled")) m_spellCheckEnabled = obj["spellCheckEnabled"].toBool(true);
                if (obj.contains("spellCheckLanguage")) m_spellCheckLanguage = obj["spellCheckLanguage"].toString("auto");
                if (obj.contains("themeMode")) m_themeMode = obj["themeMode"].toString(hasPywal ? "pywal" : "qt");
                if (obj.contains("hideScrollbars")) m_hideScrollbars = obj["hideScrollbars"].toBool(false);

                if (obj.contains("cardsPerRow")) m_cardsPerRow = obj["cardsPerRow"].toInt(3);
                if (obj.contains("importMode")) m_importMode = obj["importMode"].toString("move");
                if (obj.contains("externalFileOpenMode")) m_externalFileOpenMode = obj["externalFileOpenMode"].toString("preview");
                if (obj.contains("previewCloseAction")) m_previewCloseAction = obj["previewCloseAction"].toString("home");
                if (obj.contains("disableExternalAutoSave")) m_disableExternalAutoSave = obj["disableExternalAutoSave"].toBool(true);
                if (obj.contains("spellcheckMode")) m_spellcheckMode = obj["spellcheckMode"].toString("auto");
                if (obj.contains("disabledSpellLanguages")) m_disabledSpellLanguages = obj["disabledSpellLanguages"].toString();
                if (obj.contains("primarySpellLanguage")) m_primarySpellLanguage = obj["primarySpellLanguage"].toString();
                if (obj.contains("ignoreUppercase")) m_ignoreUppercase = obj["ignoreUppercase"].toBool(true);
                if (obj.contains("ignoreWithDigits")) m_ignoreWithDigits = obj["ignoreWithDigits"].toBool(true);
                if (obj.contains("autoDetectParagraphLanguage")) m_autoDetectParagraphLanguage = obj["autoDetectParagraphLanguage"].toBool(true);
                if (obj.contains("panelOpacity")) m_panelOpacity = qBound(20, obj["panelOpacity"].toInt(94), 100);
                if (obj.contains("animationsEnabled")) m_animationsEnabled = obj["animationsEnabled"].toBool(true);
                if (obj.contains("fontSizeScale")) m_fontSizeScale = obj["fontSizeScale"].toDouble(1.0);
                if (obj.contains("uiScale")) m_uiScale = qBound(0.75, obj["uiScale"].toDouble(1.0), 2.0);
                if (obj.contains("customThemeName")) m_customThemeName = obj["customThemeName"].toString("amarillo");
                if (obj.contains("lightMode")) m_lightMode = obj["lightMode"].toBool(false);
                if (obj.contains("syncWithQuickshell")) m_syncWithQuickshell = obj["syncWithQuickshell"].toBool(true);
                if (obj.contains("versionHistoryEnabled")) m_versionHistoryEnabled = obj["versionHistoryEnabled"].toBool(true);
                if (obj.contains("versionHistoryMax")) m_versionHistoryMax = qBound(10, obj["versionHistoryMax"].toInt(50), 200);
                if (obj.contains("versionHistoryMaxMb")) m_versionHistoryMaxMb = qBound(1, obj["versionHistoryMaxMb"].toInt(5), 100);
                if (obj.contains("persistUndo")) m_persistUndo = obj["persistUndo"].toBool(true);
                if (obj.contains("showSourceModeButton")) m_showSourceModeButton = obj["showSourceModeButton"].toBool(false);
                if (obj.contains("autoClosePairs")) m_autoClosePairs = obj["autoClosePairs"].toBool(true);
                if (obj.contains("windowControlsMode")) m_windowControlsMode = obj["windowControlsMode"].toString("auto");
                if (isForcedNoSyncConfigured()) m_syncWithQuickshell = false;

                // Migrar modos antiguos inexistentes ("dark", "light", "system")
                bool migrated = false;
                if (m_themeMode == QStringLiteral("dark")) {
                    m_themeMode = hasPywal ? QStringLiteral("pywal") : QStringLiteral("custom");
                    m_lightMode = false;
                    migrated = true;
                } else if (m_themeMode == QStringLiteral("light")) {
                    m_themeMode = QStringLiteral("custom");
                    m_lightMode = true;
                    migrated = true;
                } else if (m_themeMode == QStringLiteral("system")) {
                    m_themeMode = QStringLiteral("qt");
                    migrated = true;
                }
                file.close();
                if (migrated) save();
                return;
            }
            file.close();
            return;
        }
    }

    // Migración inicial desde legacy notes.conf si existe
    QString legacyPath = legacyConfigFilePath();
    if (QFile::exists(legacyPath)) {
        QFile lf(legacyPath);
        if (lf.open(QIODevice::ReadOnly | QIODevice::Text)) {
            QTextStream in(&lf);
            while (!in.atEnd()) {
                QString line = in.readLine().trimmed();
                if (line.isEmpty() || line.startsWith('#')) continue;
                int eq = line.indexOf('=');
                if (eq != -1) {
                    QString k = line.left(eq).trimmed();
                    QString v = line.mid(eq + 1).trimmed();
                    if (k == "notasDir" && !v.isEmpty()) m_notasDir = v;
                    else if (k == "editorFontSize") m_editorFontSize = v.toInt();
                    else if (k == "editorZoom") m_editorZoom = v.toInt();
                    else if (k == "showImagePreviews") m_showImagePreviews = (v == "true");
                    else if (k == "cyclePreviewImages") m_cyclePreviewImages = (v == "true");
                    else if (k == "blurEnabled") m_blurEnabled = (v == "true");
                    else if (k == "language") m_language = v;
                    else if (k == "spellCheckEnabled") m_spellCheckEnabled = (v == "true");
                    else if (k == "spellCheckLanguage") m_spellCheckLanguage = v;
                    else if (k == "themeMode") m_themeMode = v;
                    else if (k == "hideScrollbars") m_hideScrollbars = (v == "true");
                }
            }
            lf.close();
            save();
        }
    }
}

void ConfigBackend::save() {
    QJsonObject obj;
    QString path = configFilePath();
    QFile existingFile(path);
    if (existingFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QJsonDocument existingDoc = QJsonDocument::fromJson(existingFile.readAll());
        if (existingDoc.isObject()) {
            obj = existingDoc.object();
        }
        existingFile.close();
    }

    obj[QStringLiteral("notasDir")] = m_notasDir;
    obj[QStringLiteral("editorFontSize")] = m_editorFontSize;
    obj[QStringLiteral("editorZoom")] = m_editorZoom;
    obj[QStringLiteral("showImagePreviews")] = m_showImagePreviews;
    obj[QStringLiteral("cyclePreviewImages")] = m_cyclePreviewImages;
    obj[QStringLiteral("blurEnabled")] = m_blurEnabled;
    obj[QStringLiteral("language")] = m_language;
    obj[QStringLiteral("spellCheckEnabled")] = m_spellCheckEnabled;
    obj[QStringLiteral("spellCheckLanguage")] = m_spellCheckLanguage;
    obj[QStringLiteral("themeMode")] = m_themeMode;
    obj[QStringLiteral("hideScrollbars")] = m_hideScrollbars;

    obj[QStringLiteral("cardsPerRow")] = m_cardsPerRow;
    obj[QStringLiteral("importMode")] = m_importMode;
    obj[QStringLiteral("externalFileOpenMode")] = m_externalFileOpenMode;
    obj[QStringLiteral("previewCloseAction")] = m_previewCloseAction;
    obj[QStringLiteral("disableExternalAutoSave")] = m_disableExternalAutoSave;
    obj[QStringLiteral("spellcheckMode")] = m_spellcheckMode;
    obj[QStringLiteral("disabledSpellLanguages")] = m_disabledSpellLanguages;
    obj[QStringLiteral("primarySpellLanguage")] = m_primarySpellLanguage;
    obj[QStringLiteral("ignoreUppercase")] = m_ignoreUppercase;
    obj[QStringLiteral("ignoreWithDigits")] = m_ignoreWithDigits;
    obj[QStringLiteral("autoDetectParagraphLanguage")] = m_autoDetectParagraphLanguage;
    obj[QStringLiteral("panelOpacity")] = m_panelOpacity;
    obj[QStringLiteral("animationsEnabled")] = m_animationsEnabled;
    obj[QStringLiteral("fontSizeScale")] = m_fontSizeScale;
    obj[QStringLiteral("uiScale")] = m_uiScale;
    obj[QStringLiteral("customThemeName")] = m_customThemeName;
    obj[QStringLiteral("lightMode")] = m_lightMode;
    obj[QStringLiteral("syncWithQuickshell")] = m_syncWithQuickshell;
    obj[QStringLiteral("versionHistoryEnabled")] = m_versionHistoryEnabled;
    obj[QStringLiteral("versionHistoryMax")] = m_versionHistoryMax;
    obj[QStringLiteral("versionHistoryMaxMb")] = m_versionHistoryMaxMb;
    obj[QStringLiteral("persistUndo")] = m_persistUndo;
    obj[QStringLiteral("showSourceModeButton")] = m_showSourceModeButton;
    obj[QStringLiteral("autoClosePairs")] = m_autoClosePairs;
    obj[QStringLiteral("windowControlsMode")] = m_windowControlsMode;

    if (isForcedNoSyncConfigured()) {
        obj[QStringLiteral("syncWithQuickshell")] = false;
    }

    QFileInfo fi(path);
    fi.dir().mkpath(QStringLiteral("."));

    QSaveFile file(path);
    if (file.open(QIODevice::WriteOnly | QIODevice::Text)) {
        file.write(QJsonDocument(obj).toJson(QJsonDocument::Indented));
        file.commit();
    }
}

void ConfigBackend::reload() {
    load();
    if (hasQuickshellConfig()) {
        loadQuickshellConfig();
    }
    emit hasQuickshellConfigChanged();
    emit syncWithQuickshellChanged();
    emit notasDirChanged();
    emit editorFontSizeChanged();
    emit editorZoomChanged();
    emit showImagePreviewsChanged();
    emit cyclePreviewImagesChanged();
    emit blurEnabledChanged();
    emit languageChanged();
    emit spellCheckEnabledChanged();
    emit spellCheckLanguageChanged();
    emit themeModeChanged();
    emit hideScrollbarsChanged();

    emit cardsPerRowChanged();
    emit importModeChanged();
    emit externalFileOpenModeChanged();
    emit previewCloseActionChanged();
    emit disableExternalAutoSaveChanged();
    emit spellcheckModeChanged();
    emit disabledSpellLanguagesChanged();
    emit primarySpellLanguageChanged();
    emit ignoreUppercaseChanged();
    emit ignoreWithDigitsChanged();
    emit autoDetectParagraphLanguageChanged();
    emit panelOpacityChanged();
    emit animationsEnabledChanged();
    emit fontSizeScaleChanged();
    emit uiScaleChanged();
    emit customThemeNameChanged();
    emit lightModeChanged();
    emit versionHistoryEnabledChanged();
    emit versionHistoryMaxChanged();
    emit versionHistoryMaxMbChanged();
    emit persistUndoChanged();
    emit showSourceModeButtonChanged();
    emit autoClosePairsChanged();
    emit windowControlsModeChanged();
}

// ═════════════════════════════════════════════════════════════════════════════
// 6. SpellBackend Implementation
// ═════════════════════════════════════════════════════════════════════════════

SpellBackend::SpellBackend(QObject *parent)
    : QObject(parent)
{
    m_spellPool.setMaxThreadCount(1);
    m_spellPool.setExpiryTimeout(10000);
    discoverDictionaries();
    loadPersonalWords();
}

SpellBackend::~SpellBackend() {
    m_spellPool.clear();
    m_spellPool.waitForDone(1500);
    notas_spell_unload();
}

QString SpellBackend::listDictionariesJson() const {
    char *resPtr = notas_spell_list_json();
    if (!resPtr) return QStringLiteral("[]");
    QString json = QString::fromUtf8(resPtr);
    notas_free_string(resPtr);
    return json;
}

void SpellBackend::unloadDictionaries() {
    notas_spell_unload();
#ifdef __GLIBC__
    malloc_trim(0);
#endif
}

void SpellBackend::checkWordsBatchAsync(int requestId, const QVariantList &langSpecs, const QStringList &words) {
    if (langSpecs.isEmpty() || words.isEmpty()) {
        QMetaObject::invokeMethod(this, [this, requestId]() {
            emit batchChecked(requestId, QJsonObject());
        }, Qt::QueuedConnection);
        return;
    }

    QJsonArray specsArr;
    for (const QVariant &v : langSpecs) {
        QVariantMap m = v.toMap();
        QString code = m.value(QStringLiteral("code")).toString();
        QString path = m.value(QStringLiteral("path")).toString();
        if (code.isEmpty() && path.isEmpty()) continue;
        QJsonObject obj;
        obj.insert(QStringLiteral("code"), code);
        obj.insert(QStringLiteral("path"), path.isEmpty() ? code : path);
        specsArr.append(obj);
    }

    QJsonArray wordsArr;
    for (const QString &w : words) {
        wordsArr.append(w);
    }

    const QByteArray langsBytes = QJsonDocument(specsArr).toJson(QJsonDocument::Compact);
    const QByteArray wordsBytes = QJsonDocument(wordsArr).toJson(QJsonDocument::Compact);
    const QByteArray personalBytes = personalDicPath().toUtf8();
    QPointer<SpellBackend> self(this);

    m_spellPool.start([self, requestId, langsBytes, wordsBytes, personalBytes]() {
        char *resPtr = notas_spell_check_batch(langsBytes.constData(), wordsBytes.constData(), personalBytes.constData());
        QJsonObject obj;
        if (resPtr) {
            QJsonDocument doc = QJsonDocument::fromJson(QByteArray(resPtr));
            notas_free_string(resPtr);
            if (doc.isObject()) {
                obj = doc.object();
            }
        }
        if (!self.isNull()) {
            QMetaObject::invokeMethod(self.data(), [self, requestId, obj]() {
                if (!self.isNull()) {
                    emit self->batchChecked(requestId, obj);
                }
            }, Qt::QueuedConnection);
        }
    });
}

void SpellBackend::refreshDictionaries() {
    discoverDictionaries();
    loadPersonalWords();
}

QString SpellBackend::personalDicPath() const {
    return xdgConfigBaseDir() + QStringLiteral("/criperto-notes/personal.dic");
}

void SpellBackend::discoverDictionaries() {
    m_availableDictionaries.clear();
    // Diccionarios base integrados en el binario vía Spellbook
    m_availableDictionaries << QStringLiteral("es_AR") << QStringLiteral("es_ES") << QStringLiteral("en_US");

    const QStringList paths = {
        xdgDataBaseDir() + QStringLiteral("/criperto-notes/dictionaries"),
        QDir::homePath() + QStringLiteral("/.local/share/criperto-notes/dictionaries"),
        QStringLiteral("/app/share/criperto-notes/dictionaries"),
        QStringLiteral("/usr/share/criperto-notes/dictionaries")
    };

    for (const auto &p : paths) {
        QDir d(p);
        if (d.exists()) {
            const auto entries = d.entryList({QStringLiteral("*.dic")}, QDir::Files);
            for (const auto &e : entries) {
                QString lang = QFileInfo(e).baseName();
                if (!m_availableDictionaries.contains(lang)) {
                    m_availableDictionaries.append(lang);
                }
            }
        }
    }
    emit availableDictionariesChanged();
}

void SpellBackend::loadPersonalWords() {
    m_personalWords.clear();
    QString p = personalDicPath();
    QFileInfo fi(p);
    if (!fi.exists()) {
        fi.dir().mkpath(QStringLiteral("."));
        QFile initFile(p);
        if (initFile.open(QIODevice::WriteOnly | QIODevice::Text)) {
            initFile.close();
        }
    }
    QFile f(p);
    if (f.open(QIODevice::ReadOnly | QIODevice::Text)) {
        QTextStream in(&f);
        while (!in.atEnd()) {
            QString w = in.readLine().trimmed();
            if (!w.isEmpty() && !m_personalWords.contains(w)) {
                m_personalWords.append(w);
            }
        }
        f.close();
    }
    emit personalWordsChanged();
}

void SpellBackend::savePersonalWords() {
    QString p = personalDicPath();
    QFileInfo fi(p);
    fi.dir().mkpath(QStringLiteral("."));

    QSaveFile f(p);
    if (f.open(QIODevice::WriteOnly | QIODevice::Text)) {
        QTextStream out(&f);
        for (const auto &w : m_personalWords) {
            out << w << "\n";
        }
        f.commit();
    }
}

void SpellBackend::addPersonalWord(const QString &word) {
    QString clean = word.trimmed();
    if (clean.isEmpty() || m_personalWords.contains(clean)) return;
    m_personalWords.append(clean);
    savePersonalWords();
    emit personalWordsChanged();
}

void SpellBackend::removePersonalWord(const QString &word) {
    QString clean = word.trimmed();
    if (m_personalWords.removeAll(clean) > 0) {
        savePersonalWords();
        emit personalWordsChanged();
    }
}

void SpellBackend::clearPersonalWords() {
    if (!m_personalWords.isEmpty()) {
        m_personalWords.clear();
        savePersonalWords();
        emit personalWordsChanged();
    }
}

QJsonObject SpellBackend::checkWords(const QString &lang, const QStringList &words) {
    QJsonObject result;
    if (words.isEmpty()) return result;

    QString dict = lang;
    if (dict == "auto" || dict.isEmpty() || !m_availableDictionaries.contains(dict)) {
        dict = m_availableDictionaries.contains("es_AR")
            ? QStringLiteral("es_AR")
            : (m_availableDictionaries.contains("es_ES")
                ? QStringLiteral("es_ES")
                : m_availableDictionaries.value(0, QStringLiteral("es_AR")));
    }

    QString dictArg = dict;
    const QStringList searchDirs = {
        xdgDataBaseDir() + QStringLiteral("/criperto-notes/dictionaries"),
        QDir::homePath() + QStringLiteral("/.local/share/criperto-notes/dictionaries"),
        QStringLiteral("/app/share/criperto-notes/dictionaries"),
        QStringLiteral("/usr/share/criperto-notes/dictionaries")
    };
    for (const auto &d : searchDirs) {
        QString candidate = d + QStringLiteral("/") + dict;
        if (QFile::exists(candidate + QStringLiteral(".dic")) && QFile::exists(candidate + QStringLiteral(".aff"))) {
            dictArg = candidate;
            break;
        }
    }

    QJsonArray specsArr;
    QJsonObject specObj;
    specObj.insert(QStringLiteral("code"), dict);
    specObj.insert(QStringLiteral("path"), dictArg);
    specsArr.append(specObj);

    QJsonArray wordsArr;
    for (const QString &w : words) {
        if (!m_personalWords.contains(w, Qt::CaseInsensitive)) {
            wordsArr.append(w);
        }
    }
    if (wordsArr.isEmpty()) return result;

    const QByteArray langsBytes = QJsonDocument(specsArr).toJson(QJsonDocument::Compact);
    const QByteArray wordsBytes = QJsonDocument(wordsArr).toJson(QJsonDocument::Compact);
    const QByteArray personalBytes = personalDicPath().toUtf8();
    char *resPtr = notas_spell_check_batch(langsBytes.constData(), wordsBytes.constData(), personalBytes.constData());
    if (!resPtr) return result;

    QJsonDocument doc = QJsonDocument::fromJson(QByteArray(resPtr));
    notas_free_string(resPtr);
    if (!doc.isObject()) return result;

    const QJsonObject rawObj = doc.object();
    for (auto it = rawObj.constBegin(); it != rawObj.constEnd(); ++it) {
        const QJsonObject entry = it.value().toObject();
        if (entry.value(QStringLiteral("ok")).toBool(true)) continue;
        QJsonArray suggArr;
        const QJsonObject byLang = entry.value(QStringLiteral("sugsByLang")).toObject();
        if (byLang.contains(dict)) {
            suggArr = byLang.value(dict).toArray();
        } else if (!byLang.isEmpty()) {
            suggArr = byLang.constBegin().value().toArray();
        }
        QJsonObject item;
        item.insert(QStringLiteral("valid"), false);
        item.insert(QStringLiteral("suggestions"), suggArr);
        result.insert(it.key(), item);
    }

    return result;
}

// ── 7. CodeSyntaxHighlighter ────────────────────────────────────────────────
CodeSyntaxHighlighter::CodeSyntaxHighlighter(QObject *parent)
    : QSyntaxHighlighter(parent) {
    rebuildRules();
}

void CodeSyntaxHighlighter::setTextDocument(QQuickTextDocument *doc) {
    if (m_quickDoc == doc) return;
    m_quickDoc = doc;
    setDocument(doc ? doc->textDocument() : nullptr);
    emit textDocumentChanged();
    if (document() && m_enabled) {
        rehighlight();
    }
}

void CodeSyntaxHighlighter::setLanguage(const QString &lang) {
    if (m_language == lang) return;
    m_language = lang;
    m_canonLang = canonicalLang(lang);
    rebuildRules();
    emit languageChanged();
    if (document()) rehighlight();
}

void CodeSyntaxHighlighter::setEnabled(bool en) {
    if (m_enabled == en) return;
    m_enabled = en;
    emit enabledChanged();
    if (document()) rehighlight();
}

void CodeSyntaxHighlighter::setKeywordColor(const QColor &c) {
    if (m_keywordColor == c) return;
    m_keywordColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setStringColor(const QColor &c) {
    if (m_stringColor == c) return;
    m_stringColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setCommentColor(const QColor &c) {
    if (m_commentColor == c) return;
    m_commentColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setNumberColor(const QColor &c) {
    if (m_numberColor == c) return;
    m_numberColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setTypeColor(const QColor &c) {
    if (m_typeColor == c) return;
    m_typeColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setFunctionColor(const QColor &c) {
    if (m_functionColor == c) return;
    m_functionColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}
void CodeSyntaxHighlighter::setOperatorColor(const QColor &c) {
    if (m_operatorColor == c) return;
    m_operatorColor = c;
    emit themeColorsChanged();
    if (document()) rehighlight();
}

QString CodeSyntaxHighlighter::canonicalLang(const QString &raw) const {
    const QString l = raw.trimmed().toLower();
    if (l == QLatin1String("py") || l == QLatin1String("pyw") || l == QLatin1String("python3")) return QStringLiteral("python");
    if (l == QLatin1String("rs")) return QStringLiteral("rust");
    if (l == QLatin1String("js") || l == QLatin1String("mjs") || l == QLatin1String("cjs") || l == QLatin1String("jsx")) return QStringLiteral("javascript");
    if (l == QLatin1String("ts") || l == QLatin1String("tsx")) return QStringLiteral("typescript");
    if (l == QLatin1String("sh") || l == QLatin1String("zsh") || l == QLatin1String("fish") || l == QLatin1String("shell")) return QStringLiteral("bash");
    if (l == QLatin1String("yml")) return QStringLiteral("yaml");
    if (l == QLatin1String("conf") || l == QLatin1String("cfg") || l == QLatin1String("desktop") || l == QLatin1String("service") || l == QLatin1String("env")) return QStringLiteral("ini");
    if (l == QLatin1String("htm") || l == QLatin1String("xml") || l == QLatin1String("svg")) return QStringLiteral("html");
    if (l == QLatin1String("md") || l == QLatin1String("mdx")) return QStringLiteral("markdown");
    if (l == QLatin1String("c++") || l == QLatin1String("cc") || l == QLatin1String("cxx") || l == QLatin1String("hpp") || l == QLatin1String("h")) return QStringLiteral("cpp");
    if (l == QLatin1String("jsonc")) return QStringLiteral("json");
    if (l == QLatin1String("scss")) return QStringLiteral("css");
    return l;
}

QTextCharFormat CodeSyntaxHighlighter::formatForRole(int role) const {
    QTextCharFormat fmt;
    switch (role) {
    case 0: // keyword
        fmt.setForeground(m_keywordColor);
        fmt.setFontWeight(QFont::DemiBold);
        break;
    case 1: // type / builtin / heading / section
        fmt.setForeground(m_typeColor);
        fmt.setFontWeight(QFont::DemiBold);
        break;
    case 2: // function
        fmt.setForeground(m_functionColor);
        break;
    case 3: // number / constant
        fmt.setForeground(m_numberColor);
        break;
    case 4: // string
        fmt.setForeground(m_stringColor);
        break;
    case 5: // comment
        fmt.setForeground(m_commentColor);
        fmt.setFontItalic(true);
        break;
    case 6: // operator / tag / key
        fmt.setForeground(m_operatorColor);
        break;
    default:
        break;
    }
    return fmt;
}

void CodeSyntaxHighlighter::rebuildRules() {
    m_rules.clear();
    const QString &l = m_canonLang;
    if (l.isEmpty() || l == QLatin1String("text") || l == QLatin1String("plain") || l == QLatin1String("txt")) {
        return;
    }

    auto addWordList = [this](const QStringList &words, int role) {
        if (words.isEmpty()) return;
        QString pat = QStringLiteral("\\b(") + words.join(QLatin1Char('|')) + QStringLiteral(")\\b");
        m_rules.push_back({ QRegularExpression(pat), role, 0 });
    };

    if (l == QLatin1String("markdown")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("^#{1,6}\\s.*$")), 1, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("^\\s*([*+-]|\\d+\\.|>)\\s")), 6, 1 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("`[^`]+`")), 4, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\*\\*[^*]+\\*\\*|__[^_]+__")), 0, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("!?\\[[^\\]]*\\]\\([^)]*\\)")), 2, 0 });
        return;
    }

    if (l == QLatin1String("json")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("\"([^\"\\\\]|\\\\.)*\"(?=\\s*:)")), 6, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("(?<!:)\\s*\"([^\"\\\\]|\\\\.)*\"(?!\\s*:)")), 4, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\b(true|false|null)\\b")), 0, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("-?\\b\\d+(\\.\\d+)?([eE][+-]?\\d+)?\\b")), 3, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("//[^\\n]*")), 5, 0 });
        return;
    }

    if (l == QLatin1String("yaml") || l == QLatin1String("toml") || l == QLatin1String("ini")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("^\\s*\\[[^\\]]+\\]")), 1, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("^\\s*[-]?\\s*([A-Za-z0-9_.-]+)(?=\\s*[:=])")), 6, 1 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\"([^\"\\\\]|\\\\.)*\"|'([^'\\\\]|\\\\.)*'")), 4, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\b(true|false|yes|no|on|off|null)\\b")), 0, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\b\\d+(\\.\\d+)?\\b")), 3, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("(^|\\s)[#;][^\\n]*")), 5, 0 });
        return;
    }

    if (l == QLatin1String("html") || l == QLatin1String("css")) {
        if (l == QLatin1String("html")) {
            m_rules.push_back({ QRegularExpression(QStringLiteral("</?([A-Za-z][A-Za-z0-9:-]*)")), 0, 1 });
            m_rules.push_back({ QRegularExpression(QStringLiteral("\\b([A-Za-z-]+)(?=\\s*=)")), 6, 1 });
        } else {
            m_rules.push_back({ QRegularExpression(QStringLiteral("([.#]?[A-Za-z_-][A-Za-z0-9_-]*)(?=\\s*\\{)")), 1, 1 });
            m_rules.push_back({ QRegularExpression(QStringLiteral("\\b([a-z-]+)(?=\\s*:)")), 6, 1 });
            m_rules.push_back({ QRegularExpression(QStringLiteral("#[0-9A-Fa-f]{3,8}\\b")), 3, 0 });
        }
        m_rules.push_back({ QRegularExpression(QStringLiteral("\"([^\"\\\\]|\\\\.)*\"|'([^'\\\\]|\\\\.)*'")), 4, 0 });
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\b\\d+(\\.\\d+)?(px|em|rem|%|vh|vw|s|ms)?\\b")), 3, 0 });
        return;
    }

    // Lenguajes de programación generales
    QStringList keywords;
    QStringList types;

    if (l == QLatin1String("lua")) {
        keywords = { "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
                     "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then",
                     "true", "until", "while" };
        types = { "self", "_G", "table", "string", "math", "io", "os", "coroutine", "package", "hl" };
    } else if (l == QLatin1String("python")) {
        keywords = { "False", "None", "True", "and", "as", "assert", "async", "await", "break",
                     "class", "continue", "def", "del", "elif", "else", "except", "finally", "for",
                     "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not",
                     "or", "pass", "raise", "return", "try", "while", "with", "yield" };
        types = { "self", "cls", "int", "float", "str", "bool", "list", "dict", "set", "tuple", "object", "Exception" };
    } else if (l == QLatin1String("rust")) {
        keywords = { "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else",
                     "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop",
                     "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
                     "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while" };
        types = { "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128",
                  "usize", "f32", "f64", "bool", "char", "str", "String", "Vec", "Option", "Result",
                  "Some", "None", "Ok", "Err", "Box", "Arc", "Rc", "HashMap", "PathBuf" };
    } else if (l == QLatin1String("javascript") || l == QLatin1String("typescript") || l == QLatin1String("qml")) {
        keywords = { "as", "async", "await", "break", "case", "catch", "class", "component", "const",
                     "continue", "debugger", "default", "delete", "do", "else", "enum", "export",
                     "extends", "false", "finally", "for", "from", "function", "if", "implements",
                     "import", "in", "instanceof", "interface", "let", "new", "null", "of",
                     "pragma", "property", "readonly", "required", "return", "signal", "static",
                     "super", "switch", "this", "throw", "true", "try", "type", "typeof",
                     "undefined", "var", "void", "while", "with", "yield" };
        types = { "Array", "Boolean", "Date", "Error", "Function", "Item", "JSON", "ListModel", "Map",
                  "Math", "Number", "Object", "Promise", "Qt", "QtObject", "Rectangle", "RegExp",
                  "RowLayout", "ColumnLayout", "Set", "String", "Text", "TextEdit", "TextInput",
                  "Timer", "MouseArea", "Flickable", "Repeater", "Image", "int", "real", "bool", "string", "var", "color" };
    } else if (l == QLatin1String("bash")) {
        keywords = { "case", "do", "done", "elif", "else", "esac", "fi", "for", "function",
                     "if", "in", "local", "export", "readonly", "return", "select", "then", "until", "while", "true", "false" };
        types = { "echo", "printf", "cd", "pwd", "ls", "grep", "rg", "sed", "awk", "find", "sudo", "pacman", "git", "exit" };
    } else if (l == QLatin1String("sql")) {
        keywords = { "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE",
                     "CREATE", "TABLE", "ALTER", "DROP", "JOIN", "INNER", "LEFT", "RIGHT", "ON",
                     "GROUP", "BY", "ORDER", "ASC", "DESC", "LIMIT", "AND", "OR", "NOT", "NULL", "AS",
                     "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
                     "create", "table", "join", "on", "group", "by", "order", "limit", "and", "or", "not", "null", "as" };
        types = { "INT", "INTEGER", "TEXT", "VARCHAR", "BOOLEAN", "FLOAT", "TIMESTAMP" };
    } else {
        // c / cpp / genérico
        keywords = { "auto", "break", "case", "catch", "class", "const", "constexpr", "continue",
                     "default", "delete", "do", "double", "else", "enum", "explicit", "extern",
                     "false", "for", "friend", "if", "inline", "namespace", "new", "nullptr",
                     "operator", "override", "private", "protected", "public", "return", "sizeof",
                     "static", "struct", "switch", "template", "this", "throw", "true", "try",
                     "typedef", "typename", "using", "virtual", "void", "volatile", "while" };
        types = { "bool", "char", "int", "long", "short", "float", "double", "size_t", "uint8_t",
                  "int32_t", "uint32_t", "int64_t", "QString", "QObject", "QColor", "QVariant", "std" };
    }

    // 1. Números
    m_rules.push_back({ QRegularExpression(QStringLiteral("\\b(0[xX][0-9A-Fa-f_]+|0[bB][01_]+|\\d[\\d_]*(\\.[\\d_]+)?([eE][+-]?\\d+)?)\\b")), 3, 0 });
    // 2. Funciones (identificador seguido de '(')
    m_rules.push_back({ QRegularExpression(QStringLiteral("\\b([A-Za-z_][A-Za-z0-9_]*)(?=\\s*\\()")), 2, 1 });
    // 3. Palabras clave y tipos
    addWordList(keywords, 0);
    addWordList(types, 1);

    // 4. Directivas / decoradores / macros
    if (l == QLatin1String("cpp") || l == QLatin1String("c")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("^\\s*#[A-Za-z_]+")), 6, 0 });
    } else if (l == QLatin1String("python")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("^\\s*@[A-Za-z0-9_.]+")), 6, 0 });
    } else if (l == QLatin1String("rust")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("\\b[A-Za-z_][A-Za-z0-9_]*!")), 6, 0 });
    }

    // 5. Strings de una línea
    if (l == QLatin1String("javascript") || l == QLatin1String("typescript") || l == QLatin1String("qml")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("\"([^\"\\\\]|\\\\.)*\"|'([^'\\\\]|\\\\.)*'|`([^`\\\\]|\\\\.)*`")), 4, 0 });
    } else {
        m_rules.push_back({ QRegularExpression(QStringLiteral("\"([^\"\\\\]|\\\\.)*\"|'([^'\\\\]|\\\\.)*'")), 4, 0 });
    }

    // 6. Comentarios de una línea
    if (l == QLatin1String("lua") || l == QLatin1String("sql")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("--[^\\n]*")), 5, 0 });
    } else if (l == QLatin1String("python") || l == QLatin1String("bash")) {
        m_rules.push_back({ QRegularExpression(QStringLiteral("#[^\\n]*")), 5, 0 });
    } else {
        m_rules.push_back({ QRegularExpression(QStringLiteral("//[^\\n]*")), 5, 0 });
    }
}

void CodeSyntaxHighlighter::highlightDelimited(const QString &text, const QRegularExpression &startRe,
                                                 const QRegularExpression &endRe, int stateId,
                                                 const QTextCharFormat &fmt) {
    int startIdx = 0;
    if (previousBlockState() != stateId) {
        startIdx = text.indexOf(startRe);
    }
    while (startIdx >= 0) {
        int searchFrom = (previousBlockState() == stateId && startIdx == 0)
            ? 0
            : startIdx + startRe.match(text, startIdx).capturedLength();
        QRegularExpressionMatch endMatch = endRe.match(text, searchFrom);
        int endIdx = endMatch.hasMatch() ? endMatch.capturedStart() : -1;
        int len = 0;
        if (endIdx == -1) {
            setCurrentBlockState(stateId);
            len = text.length() - startIdx;
        } else {
            len = endIdx - startIdx + endMatch.capturedLength();
        }
        setFormat(startIdx, len, fmt);
        startIdx = text.indexOf(startRe, startIdx + len);
    }
}

void CodeSyntaxHighlighter::highlightBlock(const QString &text) {
    if (!m_enabled || m_rules.isEmpty()) {
        setCurrentBlockState(0);
        return;
    }

    setCurrentBlockState(0);

    for (const Rule &r : m_rules) {
        QRegularExpressionMatchIterator it = r.pattern.globalMatch(text);
        const QTextCharFormat fmt = formatForRole(r.role);
        while (it.hasNext()) {
            QRegularExpressionMatch m = it.next();
            int start = m.capturedStart(r.captureGroup);
            int len = m.capturedLength(r.captureGroup);
            if (start >= 0 && len > 0) {
                setFormat(start, len, fmt);
            }
        }
    }

    const QTextCharFormat commentFmt = formatForRole(5);
    const QTextCharFormat strFmt = formatForRole(4);

    if (m_canonLang == QLatin1String("lua")) {
        highlightDelimited(text, QRegularExpression(QStringLiteral("--\\[\\[")),
                           QRegularExpression(QStringLiteral("\\]\\]")), 2, commentFmt);
    } else if (m_canonLang == QLatin1String("html")) {
        highlightDelimited(text, QRegularExpression(QStringLiteral("<!--")),
                           QRegularExpression(QStringLiteral("-->")), 5, commentFmt);
    } else if (m_canonLang == QLatin1String("python")) {
        highlightDelimited(text, QRegularExpression(QStringLiteral("\"\"\"")),
                           QRegularExpression(QStringLiteral("\"\"\"")), 3, strFmt);
        if (currentBlockState() != 3) {
            highlightDelimited(text, QRegularExpression(QStringLiteral("'''")),
                               QRegularExpression(QStringLiteral("'''")), 4, strFmt);
        }
    } else if (m_canonLang == QLatin1String("javascript") || m_canonLang == QLatin1String("typescript") ||
               m_canonLang == QLatin1String("qml") || m_canonLang == QLatin1String("rust") ||
               m_canonLang == QLatin1String("cpp") || m_canonLang == QLatin1String("c") ||
               m_canonLang == QLatin1String("css")) {
        highlightDelimited(text, QRegularExpression(QStringLiteral("/\\*")),
                           QRegularExpression(QStringLiteral("\\*/")), 1, commentFmt);
    }
}

QVariantList CodeSyntaxHighlighter::lineGeometries() const {
    QVariantList list;
    QTextDocument *doc = document();
    if (!doc) return list;
    QAbstractTextDocumentLayout *layout = doc->documentLayout();
    if (!layout) return list;

    int lineNum = 1;
    for (QTextBlock blk = doc->begin(); blk.isValid(); blk = blk.next(), ++lineNum) {
        QRectF r = layout->blockBoundingRect(blk);
        QVariantMap item;
        item.insert(QStringLiteral("line"), lineNum);
        item.insert(QStringLiteral("y"), r.y());
        item.insert(QStringLiteral("height"), r.height());
        list.push_back(item);
    }
    return list;
}

int CodeSyntaxHighlighter::lineCount() const {
    QTextDocument *doc = document();
    return doc ? qMax(1, doc->blockCount()) : 1;
}
