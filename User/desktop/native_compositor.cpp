#include <QCommandLineParser>
#include <QCoreApplication>
#include <QCursor>
#include <QEnterEvent>
#include <QGuiApplication>
#include <QMouseEvent>
#include <QPointF>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickWindow>
#include <QSGRendererInterface>
#include <QTimer>
#include <QUrl>
#include <QWheelEvent>
#include <csignal>
#include <cstdio>
#include <unistd.h>

namespace {
volatile std::sig_atomic_t stopRequested = 0;
void requestStop(int) { stopRequested = 1; }

void defaultEnvironment(const char *name, const char *value) {
    if (!qEnvironmentVariableIsSet(name)) qputenv(name, value);
}

// Observe the output window before Qt Quick dispatches input to the actual
// Wayland surface item. No Q_OBJECT or additional generated meta-object is
// needed: the existing QML context exposes the observed local coordinates.
class CursorPositionObserver final : public QObject {
public:
    explicit CursorPositionObserver(QQmlContext &context) : context_(context) {
        context_.setContextProperty(QStringLiteral("bridgeCursorPosition"), position_);
    }

protected:
    bool eventFilter(QObject *watched, QEvent *event) override {
        auto *window = qobject_cast<QQuickWindow *>(watched);
        if (window == nullptr || window->objectName() != QStringLiteral("kamomeNativeOutput"))
            return false;

        QPointF position;
        switch (event->type()) {
        case QEvent::MouseMove:
        case QEvent::MouseButtonPress:
        case QEvent::MouseButtonRelease:
        case QEvent::MouseButtonDblClick:
            position = static_cast<QMouseEvent *>(event)->position();
            break;
        case QEvent::Enter:
            position = static_cast<QEnterEvent *>(event)->position();
            break;
        case QEvent::Wheel:
            position = static_cast<QWheelEvent *>(event)->position();
            break;
        default:
            return false;
        }
        if (position != position_) {
            position_ = position;
            context_.setContextProperty(QStringLiteral("bridgeCursorPosition"), position_);
        }
        // Preserve the original event and normal wl_seat delivery, including
        // button grabs, focus, and the client's own cursor surface/hotspot.
        return false;
    }

private:
    QQmlContext &context_;
    QPointF position_;
};
}

int main(int argc, char **argv) {
    defaultEnvironment("QT_QPA_PLATFORM", "linuxfb:fb=/dev/fb0:nographicsmodeswitch");
    defaultEnvironment("QT_QPA_FB_NO_LIBINPUT", "1");
    defaultEnvironment("QT_QPA_EVDEV_KEYBOARD_PARAMETERS", "/dev/input/event0");
    defaultEnvironment("QT_QPA_EVDEV_MOUSE_PARAMETERS", "/dev/input/event1");
    defaultEnvironment("QT_QPA_FONTDIR", "/usr/share/fonts/dejavu");
    defaultEnvironment("FONTCONFIG_FILE", "/etc/fonts/kamome-fonts.conf");
    qputenv("QT_QUICK_BACKEND", "software");
    qputenv("QSG_RENDER_LOOP", "basic");

    // Qt always installs its real wl_shm buffer integration. Restrict this
    // process's plugin discovery to the LinuxFB platform, so the compositor's
    // optional server-integrations cannot auto-select EGL/DRM. Other processes
    // retain their ordinary Qt plugin paths and upstream binaries.
    const QStringList platformPlugins{QStringLiteral("/usr/lib/kamome/compositor-plugins")};
    qputenv("QT_PLUGIN_PATH", "/usr/lib/kamome/compositor-plugins");
    QCoreApplication::setLibraryPaths(platformPlugins);
    QQuickWindow::setGraphicsApi(QSGRendererInterface::Software);
    QGuiApplication application(argc, argv);
    application.setApplicationName(QStringLiteral("kamome-native-compositor"));
    application.setApplicationVersion(QStringLiteral("0.5"));
    QCoreApplication::setLibraryPaths(platformPlugins);
    QGuiApplication::setOverrideCursor(QCursor(Qt::BlankCursor));

    QCommandLineParser parser;
    parser.setApplicationDescription(QStringLiteral("Native Qt Wayland to LinuxFB compositor"));
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addOption({QStringLiteral("socket"), QStringLiteral("Wayland socket name"),
                      QStringLiteral("name"), QStringLiteral("kamome-native")});
    parser.addOption({QStringLiteral("width"), QStringLiteral("Output width"),
                      QStringLiteral("pixels"), QStringLiteral("1024")});
    parser.addOption({QStringLiteral("height"), QStringLiteral("Output height"),
                      QStringLiteral("pixels"), QStringLiteral("768")});
    parser.process(application);
    bool widthOK = false, heightOK = false;
    const int width = parser.value(QStringLiteral("width")).toInt(&widthOK);
    const int height = parser.value(QStringLiteral("height")).toInt(&heightOK);
    const QString socketName = parser.value(QStringLiteral("socket"));
    if (!widthOK || !heightOK || width < 1 || height < 1 || width > 4096 || height > 4096
        || socketName.isEmpty() || socketName.contains(QLatin1Char('/'))) {
        std::fputs("Invalid output size or Wayland socket name\n", stderr);
        return 2;
    }

    QQmlApplicationEngine engine;
    engine.addImportPath(QStringLiteral("/usr/lib/qt6/qml"));
    engine.rootContext()->setContextProperty(QStringLiteral("bridgeSocketName"), socketName);
    engine.rootContext()->setContextProperty(QStringLiteral("bridgeWidth"), width);
    engine.rootContext()->setContextProperty(QStringLiteral("bridgeHeight"), height);
    CursorPositionObserver cursorPosition(*engine.rootContext());
    application.installEventFilter(&cursorPosition);
    engine.load(QUrl::fromLocalFile(QStringLiteral("/share/kamome/NativeCompositor.qml")));
    if (engine.rootObjects().isEmpty()
        || !engine.rootObjects().first()->property("created").toBool()) {
        std::fputs("KAMOME_NATIVE_COMPOSITOR_FAILED QML or Wayland server creation\n", stderr);
        return 3;
    }

    std::signal(SIGTERM, requestStop);
    std::signal(SIGINT, requestStop);
    QTimer signalPoll;
    QObject::connect(&signalPoll, &QTimer::timeout, &application, [] {
        if (stopRequested) QCoreApplication::quit();
    });
    signalPoll.start(50);
    std::printf("KAMOME_NATIVE_COMPOSITOR_READY Qt=%s platform=%s socket=%s pid=%ld renderer=software\n",
                qVersion(), qPrintable(QGuiApplication::platformName()),
                qPrintable(socketName), static_cast<long>(getpid()));
    std::fflush(stdout);
    const int result = application.exec();
    std::printf("KAMOME_NATIVE_COMPOSITOR_EXIT:%d\n", result);
    std::fflush(stdout);
    return result;
}
