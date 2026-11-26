#include <QApplication>
#include <QFont>
#include <QGuiApplication>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QScreen>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>
#include <cstdio>
#include <cstring>

// A real Qt Widgets application used to qualify the desktop runtime and input
// drivers. It deliberately identifies itself as a Qt test, not a Plasma shell.
class RuntimeWindow final : public QWidget {
public:
    explicit RuntimeWindow(bool testMode) : testMode_(testMode) {
        setWindowTitle(QStringLiteral("Kamome — Qt runtime check"));
        setObjectName(QStringLiteral("kamomeRuntimeCheck"));
        setStyleSheet(QStringLiteral(
            "QWidget#kamomeRuntimeCheck { background: #eef4f6; color: #152e39; }"
            "QLineEdit { background: white; border: 2px solid #a4bec9; border-radius: 8px;"
            "padding: 12px; color: #152e39; }"
            "QPushButton { background: #177891; color: white; border: 0px;"
            "border-radius: 8px; padding: 14px; }"
            "QPushButton:pressed { background: #0b4e65; }"));
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(72, 56, 72, 56);
        layout->setSpacing(22);
        auto *title = new QLabel(QStringLiteral("Kamome"), this);
        QFont titleFont(QStringLiteral("DejaVu Sans"), 40);
        titleFont.setBold(true);
        title->setFont(titleFont);
        layout->addWidget(title);
        auto *subtitle = new QLabel(QStringLiteral("Qt 6 · native ARM64 user process"), this);
        subtitle->setFont(QFont(QStringLiteral("DejaVu Sans"), 18));
        layout->addWidget(subtitle);
        auto *description = new QLabel(QStringLiteral(
            "This window is drawn by upstream Qt on the Kamome kernel.\n"
            "Type kamome, then click Verify input.\n"
            "Press Escape to return to the system shell."), this);
        description->setFont(QFont(QStringLiteral("DejaVu Sans"), 16));
        description->setWordWrap(true);
        layout->addWidget(description);
        entry_ = new QLineEdit(this);
        entry_->setObjectName(QStringLiteral("input"));
        entry_->setFont(QFont(QStringLiteral("DejaVu Sans"), 20));
        entry_->setPlaceholderText(QStringLiteral("kamome"));
        entry_->setMinimumHeight(64);
        layout->addWidget(entry_);
        button_ = new QPushButton(QStringLiteral("Verify input"), this);
        button_->setMinimumHeight(64);
        button_->setFont(QFont(QStringLiteral("DejaVu Sans"), 18));
        layout->addWidget(button_);
        status_ = new QLabel(QStringLiteral("Waiting for keyboard and pointer events"), this);
        status_->setFont(QFont(QStringLiteral("DejaVu Sans"), 14));
        status_->setWordWrap(true);
        layout->addWidget(status_);
        layout->addStretch();
        connect(button_, &QPushButton::clicked, this, [this] {
            if (entry_->text() != QStringLiteral("kamome")) {
                status_->setText(QStringLiteral("Please type kamome before clicking."));
                return;
            }
            status_->setText(QStringLiteral("Keyboard and pointer input verified."));
            std::puts("KAMOME_QT_INPUT_PASS");
            std::fflush(stdout);
            if (testMode_) QTimer::singleShot(2500, qApp, &QApplication::quit);
        });
        resize(1024, 768);
        entry_->setFocus();
    }

    void reportGeometry() const {
        const QPoint entryPoint = entry_->mapToGlobal(entry_->rect().center());
        const QPoint buttonPoint = button_->mapToGlobal(button_->rect().center());
        std::printf("KAMOME_QT_READY Qt=%s platform=%s entry=%d,%d button=%d,%d\n",
            qVersion(), qPrintable(QGuiApplication::platformName()),
            entryPoint.x(), entryPoint.y(), buttonPoint.x(), buttonPoint.y());
        std::fflush(stdout);
    }

protected:
    void keyPressEvent(QKeyEvent *event) override {
        if (event->key() == Qt::Key_Escape) QApplication::quit();
        else QWidget::keyPressEvent(event);
    }

private:
    bool testMode_;
    QLineEdit *entry_ = nullptr;
    QPushButton *button_ = nullptr;
    QLabel *status_ = nullptr;
};

int main(int argc, char **argv) {
    bool testMode = false;
    for (int i = 1; i < argc; ++i) if (std::strcmp(argv[i], "--test") == 0) testMode = true;
    QApplication application(argc, argv);
    application.setApplicationName(QStringLiteral("kamome-qt-check"));
    application.setOrganizationName(QStringLiteral("Kamome"));
    application.setStyle(QStringLiteral("Fusion"));
    RuntimeWindow window(testMode);
    window.show();
    QTimer::singleShot(200, &window, [&window] { window.reportGeometry(); });
    const int result = application.exec();
    std::printf("KAMOME_QT_EXIT:%d\n", result);
    std::fflush(stdout);
    return result;
}
