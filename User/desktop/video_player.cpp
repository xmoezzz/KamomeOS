#include "desktop_tools.h"

#include <QElapsedTimer>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QImage>
#include <QLabel>
#include <QMainWindow>
#include <QPainter>
#include <QProgressBar>
#include <QPushButton>
#include <QTimer>
#include <QVBoxLayout>

#include <chrono>
#include <memory>
#include <utility>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/error.h>
#include <libswscale/swscale.h>
}

namespace {

QString decodingError(int result)
{
    char message[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(result, message, sizeof message);
    return QString::fromUtf8(message);
}

struct Picture {
    QImage image;
    qint64 position = 0;
};

class Decoder {
public:
    ~Decoder()
    {
        sws_freeContext(converter);
        av_frame_free(&frame);
        av_packet_free(&packet);
        avcodec_free_context(&codec);
        avformat_close_input(&format);
    }

    bool open(const QString &path, QString &error)
    {
        const QByteArray name = QFile::encodeName(path);
        int result = avformat_open_input(&format, name.constData(), nullptr, nullptr);
        if (result < 0) return fail(result, error);
        result = avformat_find_stream_info(format, nullptr);
        if (result < 0) return fail(result, error);
        const AVCodec *implementation = nullptr;
        stream = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, &implementation, 0);
        if (stream < 0) return fail(stream, error);
        codec = avcodec_alloc_context3(implementation);
        packet = av_packet_alloc();
        frame = av_frame_alloc();
        if (!codec || !packet || !frame) return fail(AVERROR(ENOMEM), error);
        result = avcodec_parameters_to_context(codec, format->streams[stream]->codecpar);
        if (result < 0) return fail(result, error);
        result = avcodec_open2(codec, implementation, nullptr);
        if (result < 0) return fail(result, error);
        const AVStream *video = format->streams[stream];
        base = video->time_base;
        if (video->avg_frame_rate.num > 0 && video->avg_frame_rate.den > 0)
            frameDuration = qMax<qint64>(1, av_rescale_q(1, av_inv_q(video->avg_frame_rate), {1, 1000}));
        return true;
    }

    qint64 length() const
    {
        if (format->duration == AV_NOPTS_VALUE) return 0;
        return qMax<qint64>(0, av_rescale_q(format->duration, {1, AV_TIME_BASE}, {1, 1000}));
    }

    bool next(Picture &picture, QString &error)
    {
        for (;;) {
            const int ready = avcodec_receive_frame(codec, frame);
            if (ready == 0) return convert(picture, error);
            if (ready == AVERROR_EOF) return false;
            if (ready != AVERROR(EAGAIN)) return fail(ready, error);
            if (draining) return false;

            int result;
            do {
                av_packet_unref(packet);
                result = av_read_frame(format, packet);
            } while (result >= 0 && packet->stream_index != stream);
            if (result == AVERROR_EOF) draining = true;
            else if (result < 0) return fail(result, error);
            result = avcodec_send_packet(codec, draining ? nullptr : packet);
            if (result == AVERROR_EOF) return false;
            if (result < 0) return fail(result, error);
        }
    }

private:
    AVFormatContext *format = nullptr;
    AVCodecContext *codec = nullptr;
    AVPacket *packet = nullptr;
    AVFrame *frame = nullptr;
    SwsContext *converter = nullptr;
    AVRational base{};
    int stream = -1;
    qint64 frameDuration = 40;
    qint64 start = AV_NOPTS_VALUE;
    qint64 previous = -1;
    bool draining = false;

    static bool fail(int result, QString &error)
    {
        error = decodingError(result);
        return false;
    }

    bool convert(Picture &picture, QString &error)
    {
        QImage image(frame->width, frame->height, QImage::Format_RGB32);
        if (image.isNull()) return fail(AVERROR(ENOMEM), error);
        const auto format = static_cast<AVPixelFormat>(frame->format);
        converter = sws_getCachedContext(converter, frame->width, frame->height, format,
            frame->width, frame->height, AV_PIX_FMT_BGRA, SWS_BILINEAR, nullptr, nullptr, nullptr);
        if (!converter) return fail(AVERROR(ENOMEM), error);
        uint8_t *pixels[] = {image.bits(), nullptr, nullptr, nullptr};
        int strides[] = {static_cast<int>(image.bytesPerLine()), 0, 0, 0};
        const int rows = sws_scale(converter, frame->data, frame->linesize, 0, frame->height, pixels, strides);
        if (rows != image.height()) return fail(AVERROR_INVALIDDATA, error);
        const qint64 pts = frame->best_effort_timestamp;
        qint64 position = previous < 0 ? 0 : previous + frameDuration;
        if (pts != AV_NOPTS_VALUE) {
            const qint64 time = av_rescale_q(pts, base, {1, 1000});
            if (start == AV_NOPTS_VALUE) start = time - position;
            position = qMax(previous, time - start);
        }
        previous = position;
        picture = {std::move(image), position};
        return true;
    }
};

class VideoSurface : public QWidget {
public:
    VideoSurface() { setMinimumSize(320, 180); }

    void display(QImage frame)
    {
        image = std::move(frame);
        update();
    }

protected:
    void paintEvent(QPaintEvent *) override
    {
        QPainter painter(this);
        painter.fillRect(rect(), Qt::black);
        if (!image.isNull()) {
            const QSize fitted = image.size().scaled(size(), Qt::KeepAspectRatio);
            const QPoint origin((width() - fitted.width()) / 2, (height() - fitted.height()) / 2);
            painter.setRenderHint(QPainter::SmoothPixmapTransform);
            painter.drawImage(QRect(origin, fitted), image);
        }
    }

private:
    QImage image;
};

QString timeLabel(qint64 milliseconds)
{
    const qint64 seconds = milliseconds / 1000;
    return QStringLiteral("%1:%2").arg(seconds / 60).arg(seconds % 60, 2, 10, QLatin1Char('0'));
}

class Player : public QMainWindow {
public:
    explicit Player(const QString &path)
    {
        setAttribute(Qt::WA_DeleteOnClose);
        setWindowTitle(tr("Kamome Player"));
        resize(692, 550);
        auto *content = new QWidget(this);
        auto *layout = new QVBoxLayout(content);
        auto *toolbar = new QHBoxLayout;
        auto *open = new QPushButton(tr("Open Video…"));
        auto *sample = new QPushButton(tr("Play Sample"));
        toolbar->addWidget(open);
        toolbar->addWidget(sample);
        toolbar->addStretch();
        layout->addLayout(toolbar);
        screen = new VideoSurface;
        layout->addWidget(screen, 1);
        progress = new QProgressBar;
        progress->setRange(0, 1000);
        progress->setTextVisible(false);
        layout->addWidget(progress);
        auto *controls = new QHBoxLayout;
        toggle = new QPushButton(tr("Play"));
        restart = new QPushButton(tr("Restart"));
        position = new QLabel;
        controls->addWidget(toggle);
        controls->addWidget(restart);
        controls->addStretch();
        controls->addWidget(position);
        layout->addLayout(controls);
        notice = new QLabel(tr("Choose a local video. Audio output is unavailable."));
        notice->setWordWrap(true);
        layout->addWidget(notice);
        setCentralWidget(content);
        timer.setSingleShot(true);
        timer.setTimerType(Qt::PreciseTimer);
        connect(&timer, &QTimer::timeout, this, [this] { advance(); });
        connect(open, &QPushButton::clicked, this, [this] {
            pause();
            const QString selected = QFileDialog::getOpenFileName(this, tr("Open local video"),
                filePath.isEmpty() ? QStringLiteral("/share/kamome/media") : filePath,
                tr("Videos (*.mp4 *.mkv *.webm *.mov *.avi);;All files (*)"), nullptr,
                QFileDialog::DontUseNativeDialog);
            if (!selected.isEmpty()) load(selected);
        });
        connect(sample, &QPushButton::clicked, this, [this] { load(QStringLiteral("/share/kamome/media/sample.mp4")); });
        connect(toggle, &QPushButton::clicked, this, [this] {
            if (playing) pause();
            else if (finished) load(filePath);
            else play();
        });
        connect(restart, &QPushButton::clicked, this, [this] { load(filePath); });
        toggle->setEnabled(false);
        restart->setEnabled(false);
        if (!path.isEmpty()) load(path);
    }

private:
    QTimer timer;
    QElapsedTimer elapsed;
    std::unique_ptr<Decoder> decoder;
    Picture next;
    QString filePath;
    VideoSurface *screen;
    QProgressBar *progress;
    QPushButton *toggle;
    QPushButton *restart;
    QLabel *position;
    QLabel *notice;
    qint64 played = 0;
    qint64 duration = 0;
    bool playing = false;
    bool finished = false;

    void load(QString path)
    {
        pause();
        QString error;
        Picture first;
        auto media = std::make_unique<Decoder>();
        if (!QFileInfo(path).isFile()) {
            notice->setText(tr("File not found: %1").arg(path));
            return;
        }
        if (!media->open(path, error) || !media->next(first, error)) {
            notice->setText(error.isEmpty() ? tr("No video frames were found.") : tr("Cannot play video: %1").arg(error));
            return;
        }
        filePath = std::move(path);
        decoder = std::move(media);
        setWindowTitle(tr("%1 — Kamome Player").arg(QFileInfo(filePath).fileName()));
        duration = decoder->length();
        played = 0;
        next = {};
        finished = false;
        toggle->setEnabled(true);
        restart->setEnabled(true);
        notice->setText(tr("Video playback · Audio output unavailable"));
        display(std::move(first));
        play();
    }

    void display(Picture frame)
    {
        screen->display(std::move(frame.image));
        position->setText(duration > 0 ? tr("%1 / %2").arg(timeLabel(frame.position), timeLabel(duration))
                                       : timeLabel(frame.position));
        progress->setValue(duration > 0 ? static_cast<int>(qMin(1000.0, 1000.0 * frame.position / duration)) : 0);
    }

    void play()
    {
        if (!decoder || playing) return;
        playing = true;
        elapsed.start();
        toggle->setText(tr("Pause"));
        schedule();
    }

    void pause()
    {
        if (playing) played += elapsed.elapsed();
        playing = false;
        timer.stop();
        toggle->setText(tr("Play"));
    }

    void schedule()
    {
        QString error;
        if (next.image.isNull() && !decoder->next(next, error)) {
            pause();
            finished = true;
            toggle->setText(tr("Replay"));
            if (!error.isEmpty()) notice->setText(tr("Playback stopped: %1").arg(error));
            return;
        }
        const qint64 delay = qBound(qint64{0}, next.position - played - elapsed.elapsed(), qint64{INT_MAX});
        timer.start(std::chrono::milliseconds(delay));
    }

    void advance()
    {
        if (!playing) return;
        display(std::exchange(next, {}));
        schedule();
    }
};

} // namespace

void showPlayer(const QString &path) { (new Player(path))->show(); }
