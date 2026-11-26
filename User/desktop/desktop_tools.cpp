#include "desktop_tools.h"

#include <QAction>
#include <QApplication>
#include <QCloseEvent>
#include <QDir>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFontDatabase>
#include <QHBoxLayout>
#include <QIcon>
#include <QKeySequence>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QMessageBox>
#include <QMimeDatabase>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QSaveFile>
#include <QStatusBar>
#include <QTextDocument>
#include <QToolBar>
#include <QVBoxLayout>

namespace {

class Editor : public QMainWindow {
public:
    explicit Editor(const QString &path)
    {
        setAttribute(Qt::WA_DeleteOnClose);
        resize(710, 500);
        text = new QPlainTextEdit(this);
        text->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
        setCentralWidget(text);

        auto *toolbar = addToolBar(tr("File"));
        toolbar->setMovable(false);
        auto *newAction = toolbar->addAction(tr("New"), this, [this] {
            if (!discardOrSave()) return;
            text->clear();
            setPath({});
        });
        newAction->setShortcut(QKeySequence::New);
        auto *openAction = toolbar->addAction(tr("Open…"), this, [this] {
            if (!discardOrSave()) return;
            const QString selected = QFileDialog::getOpenFileName(this, tr("Open text file"),
                filePath, {}, nullptr, QFileDialog::DontUseNativeDialog);
            if (!selected.isEmpty()) openFile(selected);
        });
        openAction->setShortcut(QKeySequence::Open);
        auto *saveAction = toolbar->addAction(tr("Save"), this, [this] { saveFile(false); });
        saveAction->setShortcut(QKeySequence::Save);
        auto *saveAsAction = toolbar->addAction(tr("Save As…"), this, [this] { saveFile(true); });
        saveAsAction->setShortcut(QKeySequence::SaveAs);
        connect(text->document(), &QTextDocument::modificationChanged, this, &QWidget::setWindowModified);
        setPath({});
        if (!path.isEmpty()) openFile(path);
    }

protected:
    void closeEvent(QCloseEvent *event) override
    {
        if (discardOrSave()) event->accept();
        else event->ignore();
    }

private:
    QPlainTextEdit *text;
    QString filePath;

    void setPath(const QString &path)
    {
        filePath = path;
        const QString title = path.isEmpty() ? tr("Untitled") : QFileInfo(path).fileName();
        setWindowTitle(tr("%1[*] — Kamome Editor").arg(title));
        text->document()->setModified(false);
    }

    void openFile(const QString &path)
    {
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly)) {
            QMessageBox::warning(this, tr("Cannot open file"), file.errorString());
            return;
        }
        const QByteArray contents = file.readAll();
        if (file.error() != QFileDevice::NoError) {
            QMessageBox::warning(this, tr("Cannot read file"), file.errorString());
            return;
        }
        text->setPlainText(QString::fromUtf8(contents));
        setPath(path);
    }

    bool saveFile(bool choosePath)
    {
        const QString path = choosePath || filePath.isEmpty()
            ? QFileDialog::getSaveFileName(this, tr("Save text file"), filePath, {}, nullptr,
                                           QFileDialog::DontUseNativeDialog)
            : filePath;
        if (path.isEmpty()) return false;
        QSaveFile file(path);
        const QByteArray contents = text->toPlainText().toUtf8();
        if (!file.open(QIODevice::WriteOnly) || file.write(contents) != contents.size() || !file.commit()) {
            QMessageBox::warning(this, tr("Cannot save file"), file.errorString());
            return false;
        }
        setPath(path);
        statusBar()->showMessage(tr("Saved %1").arg(path));
        return true;
    }

    bool discardOrSave()
    {
        if (!text->document()->isModified()) return true;
        const auto choice = QMessageBox::question(this, tr("Unsaved changes"), tr("Save your changes?"),
            QMessageBox::Save | QMessageBox::Discard | QMessageBox::Cancel, QMessageBox::Save);
        return choice == QMessageBox::Discard || (choice == QMessageBox::Save && saveFile(false));
    }
};

class Files : public QMainWindow {
public:
    explicit Files(const QString &path)
    {
        setAttribute(Qt::WA_DeleteOnClose);
        setWindowTitle(tr("Kamome Files"));
        resize(680, 490);
        auto *container = new QWidget(this);
        auto *layout = new QVBoxLayout(container);
        auto *navigation = new QHBoxLayout;
        auto *home = new QPushButton(tr("Home"));
        auto *up = new QPushButton(tr("Up"));
        auto *refresh = new QPushButton(tr("Refresh"));
        location = new QLineEdit;
        location->setAccessibleName(tr("Folder path"));
        navigation->addWidget(home);
        navigation->addWidget(up);
        navigation->addWidget(location, 1);
        navigation->addWidget(refresh);
        layout->addLayout(navigation);
        listing = new QListWidget;
        layout->addWidget(listing, 1);
        auto *actions = new QHBoxLayout;
        auto *edit = new QPushButton(tr("Open in Editor"));
        auto *video = new QPushButton(tr("Play Video"));
        actions->addWidget(edit);
        actions->addWidget(video);
        actions->addStretch();
        layout->addLayout(actions);
        setCentralWidget(container);

        connect(home, &QPushButton::clicked, this, [this] { browse(QDir::homePath()); });
        connect(up, &QPushButton::clicked, this, [this] {
            QDir dir(folder);
            if (dir.cdUp()) browse(dir.absolutePath());
        });
        connect(refresh, &QPushButton::clicked, this, [this] { browse(folder); });
        connect(location, &QLineEdit::returnPressed, this, [this] { browse(location->text()); });
        connect(listing, &QListWidget::itemActivated, this, [this](QListWidgetItem *item) {
            const QString path = item->data(Qt::UserRole).toString();
            if (QFileInfo(path).isDir()) browse(path);
            else if (QMimeDatabase().mimeTypeForFile(path).name().startsWith(QStringLiteral("video/"))) showPlayer(path);
            else showEditor(path);
        });
        connect(edit, &QPushButton::clicked, this, [this] { openSelected(showEditor); });
        connect(video, &QPushButton::clicked, this, [this] { openSelected(showPlayer); });
        browse(path.isEmpty() ? QDir::homePath() : path);
    }

private:
    QLineEdit *location;
    QListWidget *listing;
    QString folder;

    void browse(const QString &path)
    {
        if (!QFileInfo(path).isDir() || !QFileInfo(path).isReadable()) {
            statusBar()->showMessage(tr("Cannot open folder: %1").arg(path));
            return;
        }
        QDir dir(path);
        folder = dir.absolutePath();
        location->setText(folder);
        listing->clear();
        const auto entries = dir.entryInfoList(QDir::AllEntries | QDir::NoDotAndDotDot,
                                               QDir::DirsFirst | QDir::Name | QDir::IgnoreCase);
        for (const QFileInfo &entry : entries) {
            auto *item = new QListWidgetItem(QIcon::fromTheme(entry.isDir() ? QStringLiteral("folder")
                : QStringLiteral("text-x-generic")), entry.fileName(), listing);
            item->setData(Qt::UserRole, entry.absoluteFilePath());
        }
        statusBar()->showMessage(tr("%n item(s)", nullptr, entries.size()));
    }

    void openSelected(void (*open)(const QString &))
    {
        const auto *item = listing->currentItem();
        if (!item) return;
        const QString path = item->data(Qt::UserRole).toString();
        if (QFileInfo(path).isFile()) open(path);
    }
};

} // namespace

void showEditor(const QString &path) { (new Editor(path))->show(); }
void showFiles(const QString &path) { (new Files(path))->show(); }

int main(int argc, char **argv)
{
    if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM")) qputenv("QT_QPA_PLATFORM", "wayland");
    if (qEnvironmentVariableIsEmpty("XDG_RUNTIME_DIR")) qputenv("XDG_RUNTIME_DIR", "/run/user/0");
    if (qEnvironmentVariableIsEmpty("WAYLAND_DISPLAY")) qputenv("WAYLAND_DISPLAY", "kamome-plasma");
    QApplication app(argc, argv);
    const QStringList args = app.arguments();
    const QString mode = args.value(1, QStringLiteral("files"));
    const QString path = args.value(2);
    QApplication::setDesktopFileName(QStringLiteral("org.kamome.") +
        (mode == QStringLiteral("player") ? QStringLiteral("Player") :
         mode == QStringLiteral("editor") ? QStringLiteral("Editor") : QStringLiteral("Files")));
    if (mode == QStringLiteral("player")) showPlayer(path);
    else if (mode == QStringLiteral("editor")) showEditor(path);
    else showFiles(path);
    return app.exec();
}
